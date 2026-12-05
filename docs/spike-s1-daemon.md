# Spike S1 — Daemon v7: abort, steer, side questions, hidden custom messages, child wakeups, second client

Issue #2 (M0), requirements `product.md` P6, `architecture.md` A2/A3/A4, `prompts.md` PR2.
Run date: 2026-12-03.

`prime-call-probe daemon-spike` was run live against the installed Prime Agent daemon
(0.10.2, protocol `prime-agent.daemon` v7). The probe creates its **own throwaway
session** (via `create` with a temp working directory and a worker-class model passed
through `--model`; nothing is hard-coded in this repository), attaches to it, runs the
scenarios below, then `kill`s the session and `delete_saved_session`s its file. No
pre-existing session, bot, or user session is ever touched.

All frames below are real observations with identifiers, paths, and model names
replaced by synthetic values (`session-alpha`, `sub-1a2b3c4d`,
`example-provider/example-model`, `~/.prime/agent/...`).

## Result overview

| # | Probe item | Result |
|---|---|---|
| 1 | `abort` family + queue commands | **VERIFIED** — with one surprise: every abort *suspends* queued input until `resume_queue` |
| 2 | `steer` during a tool call | **VERIFIED** — response is instant; delivery as a genuine user message at the next turn boundary |
| 3 | `start_side_question` while a turn runs | **VERIFIED** — concurrent, does not disturb the main turn; one per client+session |
| 4 | `customMessage` / `prefixMessages` / `append_custom_message` | **VERIFIED** for `customMessage` + `append_custom_message` (reach model context, stay hidden, persist); `prefixMessages` is silently ignored |
| 5 | `rlm.spawn` child lifecycle + parent wakeup | **VERIFIED** — child exit auto-wakes the parent via a synthetic `[child-exited: ...]` turn |
| 6 | Second client on the same session | **VERIFIED** — full multi-client attach; closing a client only detaches |

## 1 — Abort family and queue commands

Command envelope for all of these is the standard session-scoped form
(`{"type": "abort", "activeSessionId": "..."}` inside the command object).

### `get_queue`

Response data is two lanes of pending message texts:

```json
{"type": "response", "id": "cmd_9", "command": "get_queue", "success": true,
 "data": {"followUp": ["This is a queued follow-up."], "steering": []}}
```

`followUp` holds queued follow-ups (from `prompt` with `queueIfBusy: true` /
`streamingBehavior: "followUp"`), `steering` holds pending steer texts. An empty queue
is `{"followUp": [], "steering": []}`.

### Queue admission and visibility events

Every queued/steered input immediately emits a `session_action_update` session event —
this is the live queue window a client should track (no polling needed):

```json
{"type": "session_event", "activeSessionId": "session-alpha",
 "event": {"type": "session_action_update",
           "actions": {"queuedCount": 1, "steering": [],
                       "followUps": ["This is a queued follow-up."]}},
 "meta": {"sequence": 22, "cursor": {"generation": "g1", "sequence": 22}}}
```

### `clear_queue`

`success: true`; the response **data echoes the purged items**:

```json
{"type": "response", "id": "cmd_11", "command": "clear_queue", "success": true,
 "data": {"followUp": ["This is a queued follow-up."], "steering": []}}
```

`get_queue` afterwards returns both lanes empty.

### `abort`

- Response: `success: true`, `data: null`, latency ≈ **0.2 ms** (the daemon just flags
  the abort; nothing waits on the model).
- The running turn ends immediately with an assistant message carrying
  `stopReason: "aborted"` and an empty text block:

  ```json
  {"type": "session_event", "activeSessionId": "session-alpha",
   "event": {"type": "message_end",
             "message": {"role": "assistant", "content": [{"type": "text", "text": ""}],
                         "stopReason": "aborted", "errorMessage": "Request was aborted",
                         "timestamp": 1796283593742}}}
  ```

  followed by `turn_end` (with `toolResults: []`) and `agent_end`.
- **Running tool executions are killed.** When a tool call was executing at abort
  time, a `tool_execution_end` event with `details.status: "aborted"` and result text
  `"Tool execution aborted"` (`isError: true`) is emitted, a `toolResult` message with
  the same details is appended, and the underlying process is terminated: the probe
  watched a running `sleep 6` receive SIGTERM (`[bash-done pid: 321 exit: -15]`), and
  the process count dropped. If the abort lands before a tool starts (model still
  streaming), there is simply nothing to kill.
- A killed background command's completion notice can be **re-queued as a steering
  item** (`"steering": ["Background command finished: [bash-done pid: 321 exit: -15] ..."]`),
  so a client must expect abort to leave steering-lane residue.

### Every abort suspends queued input — `resume_queue` is mandatory

The single most important S1 finding for the Stop button: **all three abort variants
leave the session's queued input suspended.** Any subsequent `prompt` is refused:

```json
{"type": "response", "id": "cmd_17", "command": "prompt", "success": false,
 "error": "Cannot admit a session action while queued session input is suspended."}
```

until the client sends `{"type": "resume_queue", "activeSessionId": "..."}`. Verified
for `abort` (queue intact, suspended), and for `abort_and_clear_queue` (queue empty,
still suspended). Nuance: `resume_queue` with an **empty** queue returns
`success: false`, yet still restores admission — the next prompt then succeeds.

- `abort`: queue kept as-is (follow-ups do NOT run on their own), input suspended;
  after `resume_queue` the queued follow-up is delivered as its own turn.
- `abort_and_clear_queue`: `success: true`, data echoes the purged queue; queue empty;
  input still suspended until `resume_queue`.
- `abort_and_send_queued`: `success: true`, `data: null`; the aborted turn ends as
  above and the queued follow-up is **immediately** delivered as a new turn
  (`agent_start` → user `message_start`/`message_end` with the queued text). This is
  the only abort variant that resumes the queue by itself.

### Implications for Prime Call

- Stop button = `abort_and_clear_queue` (P6): kills the running tool, drops the queue.
- After any Stop, Prime Call must send `resume_queue` (retry on `success: false`,
  which still un-suspends) or the session will refuse the next composer message.
- `get_queue` + `session_action_update` together give `SessionCore` everything A2
  needs for queue tracking without polling.

## 2 — `steer` during a multi-second tool call

With a `sleep 8` tool call in flight:

- Response: `success: true`, `data: {"queued": true}`, latency ≈ **1 ms**.
- Confirmation event: the immediate `session_action_update` with the steer text in
  the `steering` lane is the ack. There is no dedicated `user_msg_seen`-style event.
- Delivery: at the **next turn boundary** after the running tool call finished
  (~6 s after the steer in the observed run — mid-tool-call text is not injected
  into the in-flight model stream), the steer is committed as a **genuine user
  message**: `session_action_update` with `active: {"kind": "turn", "phase":
  "committing", "label": "<steer text>"}`, then `message_start`/`message_end` with
  `role: "user"` and the steer text.
- The model demonstrably received it mid-task: the final reply included the word the
  steer asked for (`PINEAPPLE` present: YES).

Latency summary: command ack ~1 ms; visible queue admission ~1 ms; delivery into the
model at the next boundary (tool-bound, seconds); final answer reflects the steer.

## 3 — Side questions

`start_side_question` (fields `sideQuestionId`, `question`, optional `previousTurns`)
while a `sleep 10` main turn was active:

- Response: `success: true`, `data: null`, ≈ 1 ms.
- Progress arrives as top-level **`side_question_event` frames** (not wrapped in
  `session_event`, and the payload has no inner `type` — a client must classify by the
  frame's own `type`):

  ```json
  {"type": "side_question_event", "activeSessionId": "session-alpha",
   "event": {"id": "sq-alpha", "question": "Answer in one word: what color is a clear daytime sky?",
             "answer": "", "status": "running"}}
  ```

  then the same frame shape with the answer streaming (`"answer": "blue"`,
  `status: "running"`), finally `"status": "complete"` with the full answer. Total
  side-question wall time observed: < 1 s.
- **One side question per client+session**: a concurrent second `start_side_question`
  is refused (`"A side question is already running for this client and session"`).
  Sequential side questions are fine.
- `abort_side_question` on a running question: `success: true`,
  `data: {"aborted": true}` + a final frame with `"status": "cancelled"`. On a
  non-running id: `data: {"aborted": false}`.
- The main turn was undisturbed: it completed on schedule with its expected marker,
  while two side questions ran and one was aborted.

Implication for A3: `ask_about_result` maps to `start_side_question` + collecting
`side_question_event` frames. The answer is available to the client without any
turn interaction.

## 4 — Hidden custom messages (`customMessage`, `prefixMessages`, `append_custom_message`)

A custom message must be a **full custom-message struct**, and `timestamp` is a
required **u64 (epoch milliseconds)**. A custom message without `timestamp` fails the
whole turn (`turn_end` with error `injected custom message parse failed: missing
field 'timestamp'`); a string timestamp also fails (`expected u64`).

### `prompt` with `customMessage` (`display: false`)

The injected message is emitted as `message_start`/`message_end` events with
`role: "custom"` at the head of the turn, and the model demonstrably reads it (the
reply quoted the hidden marker word):

```json
{"type": "session_event", "activeSessionId": "session-alpha",
 "event": {"type": "message_end",
           "message": {"role": "custom", "customType": "prime_call_probe_marker",
                       "display": false, "content": "Probe marker: the secret word is BRAVO.",
                       "timestamp": 1796283072800}}}
```

### `append_custom_message`

The custom message rides in the **`message`** field (`customMessage` is a malformed
command; `message` parses). While the session is idle it:

- returns `success: true`, `data: null`;
- emits the same `message_start`/`message_end` custom-message events immediately;
- starts **no turn** (no `agent_start`/`turn_start` observed);
- **persists in model context**: a later turn correctly quoted the appended marker
  word that was never visible as user text.

### `prefixMessages`

`PromptInput` accepts the field at the protocol level (no parse error), but **every
shape tested was silently ignored**: plain `{"role": "user", "content": "<string>"}`,
a full user message (`content` as text blocks + `timestamp`), and a custom-message
shape. The session transcript contained only the visible user message, and the model
had not seen the prefix content (it answered from other context). Prime Call's hidden
context needs are fully covered by `customMessage` + `append_custom_message`;
`prefixMessages` appears reserved for internal use (turn restore / relay) and must
not be relied on.

### Snapshot visibility

A second client attaching to the session receives the hidden (`display: false`)
custom messages in its chunked snapshot — hidden means "not displayed", not "not
synced". A UI must filter on `display`, not assume absence.

## 5 — `rlm.spawn` child lifecycle and parent wakeup

Prompting the session to `rlm.spawn` one child and end its turn:

- Spawn is visible as a `rlm_child_update` session event (**live only**, never in
  snapshots), mirroring a `get_rlm_children` row:

  ```json
  {"type": "session_event", "activeSessionId": "session-alpha",
   "event": {"type": "rlm_child_update",
             "child": {"id": "sub-1a2b3c4d", "activeSessionId": "child-alpha",
                       "sessionName": "s1-probe-child",
                       "label": "Reply with exactly: CHILD-DONE.",
                       "status": "running", "durationMs": 0,
                       "model": "example-provider/example-model"}},
   "meta": {"sequence": 62}}
  ```

- On completion the event re-emits with `status: "done"` and — useful for A4 — an
  **`answerPreview`** field carrying the child's final answer (`"CHILD-DONE"`).
- **Child exit automatically wakes the parent**: a new parent turn is admitted whose
  active-action label identifies the wake source:

  ```json
  {"type": "session_action_update",
   "actions": {"queuedCount": 1, "steering": [], "followUps": ["..."],
               "active": {"kind": "turn", "phase": "committing",
                          "label": "[child-exited: no-reply child:s1-probe-child] Last assistant text: `CHILD-DONE`"}}}
  ```

  The parent then runs a turn and correctly reports the child's answer — the
  `rlm_child_terminal_notice` custom message (with `details.childId`, `details.kind`,
  `details.lastAssistantTextPreview`) entered its context. That notice is **not
  emitted as a live `message_end` event**; it is injected into the waking turn's
  context and appears in snapshots. A client distinguishing tracked-child wakeups
  should key on the `rlm_child_update` stream (tracked) versus the
  `session_action_update.active.label` prefix `[child-exited: ...]` (wake cause).
- A child that replies via `agent_message` wakes the parent the same way, with a live
  custom message: `customType: "agent_message"`, content
  `"[agent-message from child:s1-probe-child-2]\n\nCHILD-TWO finished"`,
  `details.senderRole: "child"`, followed by a parent turn.
- `get_rlm_children` returns the settled rows (`status`, `durationMs`,
  `answerPreview`, `label`, `model`).
- Caveat: in one run whose queue was left suspended by earlier aborts, no spontaneous
  wake occurred within 120 s of the child finishing — a suspended queue appears to
  hold back child-exited wake turns too. Prime Call's always-`resume_queue`-after-
  abort policy (section 1) covers this.

## 6 — Second client attached to the same session

- A second connection (own `clientId`) can `attach` the same `activeSessionId`
  simultaneously; `list` reports `attachedClients: 2`.
- A `prompt` sent from client B is delivered to the worker; **client A receives all
  resulting session events** (user message echo, assistant streaming, `turn_end`)
  exactly as B does. Events are fanned out to every attached client.
- Closing client B's socket only detaches: the session stays live for client A
  (verified by prompting through A afterwards), and `attachedClients` drops back.

## Transport notes re-confirmed (from the S1 runs)

- Socket discovery via `prime-agent status --json` → `socketPath` of the
  `isDefault: true` entry; framing is JSONL with multiple frames per read (handled by
  `DaemonKit.JSONLineBuffer`).
- `daemon_hello` must arrive before commands; it carries `serverCapabilities`
  (including `abort_and_send_queued`, `chunked_snapshot`, `side_question_transcript`,
  `queue_message_mutation`, ...).
- `create` with `config: {cwd, provider, model}` starts a new session; the response
  `data` has `activeSessionId` (short id, not the UUIDv7 file id) and `sessionFile`.
- `kill` → `session_closed` event (`reason: "killed"`) + a bare `heartbeats_changed`
  broadcast; `delete_saved_session` with `sessionPath` removes the saved file.
- `attach` with `capabilities: ["attach_snapshot", "event_sequence", "chunked_snapshot"]`
  streams the snapshot as `session_snapshot_begin` / `chunk` / `end` frames; the end
  frame carries `lastEventSequence` / `lastEventCursor`.
- User messages sent via `prompt`/`steer`/queued follow-ups ARE echoed as
  `message_start`/`message_end` events with `role: "user"` (content as text blocks).

## What S1 resolves in `requirements/`

- **P6** (OPEN → resolved): Stop button semantics and side-question support are now
  specified from verified behavior (see updates in `requirements/product.md`).
- **A3**: `cancel_task` → `abort_and_clear_queue` (+ `resume_queue` recovery) and
  `ask_about_result` → `start_side_question` are confirmed implementable.
- **A4**: tracked-child wakeup classification keys on `rlm_child_update` +
  `[child-exited: ...]` active-action labels; `answerPreview` gives the child final
  without an extra turn.

## 7 — Run lifecycle and wake evidence (live re-verification)

- One prompt is ONE outer run: `agent_start`, then one `turn_start`/`turn_end` pair per
  model step (a tool loop is several pairs; every step ending in tool use has a
  `toolUse` assistant message), then `agent_end`. The final reply is the last non-empty
  assistant `text`; tool-call steps carry no visible text. Prime Call maps the whole run
  to one worker turn: `turnEnded` fires at `agent_end`.
- A prompt on an idle session produces NO `session_action_update` before `agent_start`.
  Queued follow-ups, heartbeats, and child-exited wakes announce an `active` label
  first (`preparing`, then `committing` and `running` after `agent_start`).
- `active.label` is whitespace-collapsed and cut at 160 characters ending in `...`; a
  heartbeat label starts with `Heartbeat prompt: [heartbeat: ...]` and its message is a
  visible custom message (`customType: heartbeat_prompt`).
- A prompt sent with a hidden `customMessage` shows NO user message: the hidden custom
  message is the first message of the run.
- After `abort_and_clear_queue` the aborted run still ends with an `aborted` assistant
  message, `turn_end`, and `agent_end`.
