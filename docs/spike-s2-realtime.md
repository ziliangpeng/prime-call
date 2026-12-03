# Spike S2 — Realtime endpoint: 7 client-arbitration checks

Issue #3 (M0), requirements `architecture.md` A3. Run date: 2026-12-03.

`prime-call-probe realtime-spike` was run live against **an OpenAI-Realtime
compatible gateway endpoint** (a GPT-Realtime-2.x mini model), configured only
through `PRIME_CALL_REALTIME_URL`, `PRIME_CALL_API_KEY`, and `--model`. No
endpoint, key, or model default exists in this repository, and none appears in
this document.

## Result: 7/7 PASS → M5 engine is F1 (OpenAI-Realtime, client-arbitrated)

| # | Check | Result |
|---|---|---|
| 1 | No server-created responses when `turn_detection: null` / `create_response: false` | **PASS** |
| 2 | `response.create` with per-response instructions and `tools: []` | **PASS** |
| 3 | Adding a system/context text item silently | **PASS** |
| 4 | `response.cancel` + `conversation.item.truncate` at played ms | **PASS** |
| 5 | `conversation.item.delete` on an unspoken item | **PASS** |
| 6 | Exact error codes for benign soft errors | **PASS** |
| 7 | Out-of-band `conversation: "none"` response with explicit input | **PASS** |

All 7 checks passed, so per A3 (provider priority pc-001) **F1 becomes the M5
first voice engine**. F2 stays the M7 fallback/second engine; no `CallCore`
rework is needed either way.

## Findings per check

### 1 — No server-created responses

`session.update` with `"turn_detection": null` was accepted. After appending
500 ms of silence and `input_audio_buffer.commit`, no `response.created` /
`response.done` arrived within 3 s (deterministic client-arbitrated turn taking
works). A second pass after sending `session.create_response = false` also
produced no response — but note the endpoint rejects that parameter outright
(`unknown_parameter`: `Unknown parameter: 'session.create_response'`), so
**arbitration must rely on `turn_detection: null` only**; `create_response` is
not a usable gate on this dialect.

### 2 — `response.create` with per-response instructions and `tools: []`

Sent a user text item, then `response.create` with per-response `instructions`
("reply with exactly PONG") and `tools: []`. Result: `response.done` with
status `completed`, audio deltas plus transcript `PONG`, zero function calls.
Per-response instructions override session instructions as expected.

Dialect note: per-response `modalities` is **rejected** on this endpoint
(`Unknown parameter: 'response.modalities'`). `modalities` must be set once at
session level; the F1 provider must not send it inside `response.create`.
(The first spike run failed checks 2/4/7 for exactly this reason.)

### 3 — Silent system/context item

`conversation.item.create` with a `system` role text item was acknowledged and
did **not** trigger any response (no `response.*` for 2.5 s). The ack event on
this endpoint is `conversation.item.added` (see dialect notes below), so the
F1 provider must accept both ack names.

### 4 — Cancel + truncate at played milliseconds

Started a long counting response, let ~11.6 s of audio play, then sent
`response.cancel` followed by `conversation.item.truncate` with the item id,
`content_index`, and the exact played `audio_end_ms`. Observed:
`conversation.item.truncated` ack, `response.done` with status `cancelled`,
**zero audio deltas after `response.done`**. A few audio deltas that were
already in flight arrived between the cancel send and `response.done` —
expected; `AudioIO`'s barge-in flush must gate on `response.done` (or the
absence of further deltas), not on the cancel send alone.

### 5 — Delete an unspoken item

A user text item that was never part of any response was deleted cleanly via
`conversation.item.delete` (`conversation.item.deleted` ack, no error event).
Retract-before-speak and scratch-context pruning both work.

### 6 — Exact codes for the benign soft errors

Both benign soft errors return structured `error` events (type
`invalid_request_error`) and leave the connection fully usable:

| Trigger | Code | Message (abridged) |
|---|---|---|
| `response.cancel` with no response in flight | `response_cancel_not_active` | "Cancellation failed: no active response found" |
| `response.create` while a response is active | `conversation_already_has_active_response` | "… Wait until the response is finished before creating a new one" |
| commit on an empty input audio buffer (probed additionally) | `input_audio_buffer_commit_empty` | "buffer too small …" |

These three codes are classified as benign soft errors in
`VoiceProviders.RealtimeDialect.benignSoftErrorCodes`; `CallCoordinator` may
ignore them while it owns the Floor.

### 7 — Out-of-band `conversation: "none"` response with explicit input

`response.create` with `conversation: "none"`, explicit `input` (user text),
per-response instructions, and `tools: []` completed with status `completed`,
audio deltas, and the exact requested announcement transcript. **Zero
conversation items were created** for either the explicit input or the output —
the response is genuinely out-of-band. This is the green light for the
foreground `Digester` to synthesize speech (A3: no worker output markers, no
Text-Mode bleed) without polluting the main conversation.

## Dialect shapes (generic, for the M5 F1 provider)

- Audio delta: `response.output_audio.delta` (GA naming; the beta name
  `response.audio.delta` did not appear on this endpoint but is parsed too).
- Audio transcript delta: `response.output_audio_transcript.delta`.
- Item-create ack: `conversation.item.added` (newer GPT-Realtime-2.x naming);
  the reference-dialect name `conversation.item.created` must also be accepted.
- Item delete ack: `conversation.item.deleted`; truncate ack:
  `conversation.item.truncated` (echoes `item_id`, `content_index`,
  `audio_end_ms`).
- Response lifecycle: `response.created` → deltas → `response.done` with
  `response.status` (`completed` / `cancelled`).
- Error events: `{"type":"error","error":{"type","code","message"}}`.
- `modalities` is session-level only; `session.create_response` is not
  supported; `turn_detection: null` is the arbitration gate.
- Frame size: no observed limit below several MiB; the spike client raises the
  WebSocket `maximumMessageSize` to 16 MiB and the parser handles >1 MiB
  frames (covered by a unit test with a ~1.07 MiB frame).

## Reproducing

```bash
export PRIME_CALL_REALTIME_URL="wss://<your-realtime-endpoint>"   # no default exists
export PRIME_CALL_API_KEY="<your-key>"                            # never printed or logged
swift build
.build/debug/prime-call-probe realtime-spike --model <realtime-model-id>
```

Exit code 0 only when all 7 checks pass. The tool prints per-check PASS/FAIL
with sanitized details, the observed audio-delta wire name, and every error
event code seen during the run.
