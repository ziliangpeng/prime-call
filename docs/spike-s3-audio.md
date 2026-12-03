# Spike S3 — macOS Audio: VoiceProcessingIO AEC, route changes, flush latency

Issue #4, requirements A6/A7. Status: **non-interactive measurements recorded below**;
the two live measurements (route change on real devices, speaker residual echo) need
a human at the keyboard — exact commands are in sections 4 and 5, with result tables
to fill in. Nothing below is fabricated: every number in sections 1–3 comes from a
real run of `prime-call-probe audio-spike` / the CI test suite on the recorded date.

Environment: MacBook Pro (Apple Silicon), macOS 26, Xcode Command Line Tools (Swift 6.3),
built-in microphone and speakers. Offline measurements use `AVAudioEngine` manual
rendering at 24 kHz mono, 512-frame cycles — the same code path as the hardware-free
`AudioIOTests`.

## 1. VoiceProcessingIO input format (measured, non-interactive)

`prime-call-probe audio-spike formats` (queries formats only; the engine is never
started, no microphone permission needed):

| What | Format |
|---|---|
| Input hardware format (before VPIO) | Float32, 48 000 Hz, 1 ch, non-interleaved |
| Engine tap format (before VPIO) | Float32, 48 000 Hz, 1 ch, non-interleaved |
| Input hardware format (after `setVoiceProcessingEnabled(true)`) | Float32, 48 000 Hz, **9 ch**, non-interleaved |
| Engine tap format (after VPIO) | Float32, 48 000 Hz, **9 ch**, non-interleaved |
| Engine output format | Float32, 48 000 Hz, 2 ch, non-interleaved |
| `inputNode.isVoiceProcessingEnabled` after enable | `true` |
| `outputNode.isVoiceProcessingEnabled` after enable | `true` |

Findings:

- Enabling voice processing changes the input node's format from 1 ch to a **9-channel
  48 kHz** format (the VPIO unit exposes the full microphone-array layout on this
  hardware). Any production input tap must not assume a mono format.
- `PCMConverter` accepts the 9-channel format (ratio 0.5 to 24 kHz mono Int16) and
  currently mixes **all** channels equally. Which channel(s) carry the AEC-processed
  signal is not observable without a live capture — **M4 must verify per-channel
  content once** (e.g. speak while capturing, compare per-channel RMS) and, if only a
  subset is the processed mic, select channels instead of averaging. Recorded as an
  M4 follow-up; no change needed for the spike.

## 2. Conversion to 24 kHz mono Int16 (measured, hardware-free)

`PCMConverter` (AVAudioConverter + manual mono mixdown) is covered by
`Tests/AudioIOTests/PCMConverterTests.swift`, which runs in headless CI:

- Interleaved stereo 48 kHz Float32 → mono: L=0.5/R=0.5 comes out as Int16 ≈ 16 384
  (0.5 full-scale) in steady state; L=0.5/R=-0.5 comes out as silence (mixdown works).
- Non-interleaved stereo 44.1 kHz (non-integer ratio, gcd 60) → 24 kHz: 4 410 frames in
  → ~2 400 samples out, steady-state DC value exact to ≤ 3 LSB.
- Int16 mono 32 kHz in → 24 kHz Int16 out: value passes through (12 000 in ≈ 12 000 out).
- Upsampling 16 kHz → 24 kHz works (1 600 frames → ~2 400 samples).
- Streaming in 100-frame chunks is continuous: 48 × 100 frames → ~2 400 samples, no
  per-chunk glitches (steady-state window deviation ≤ 3 LSB).
- Resampler priming: without an end-of-stream signal the converter withholds a
  filter-delay tail (~256 samples at 48→24 kHz); `finish()` drains it. Roughly the
  first/last 100 output samples ramp — the pipeline must not treat them as signal.

## 3. Atomic-epoch playback flush latency + played-sample counting (measured, offline)

`prime-call-probe audio-spike flush` (offline manual rendering, deterministic — the
same assertions run in `Tests/AudioIOTests/ManualRenderTests.swift` and
`EpochPlayerTests.swift`):

- Render cycle: 512 frames @ 24 kHz = **21.33 ms**.
- Epoch gating (I1): a push tagged with a stale `uttId` appends **0** samples.
- Flush (I3): with 4 096 stale samples pending, the **first render cycle after the
  flush emits 0 old-epoch samples** (the whole backlog is consumed silently in that
  cycle) and 512 fresh-epoch samples — fresh audio is never delayed behind stale data.
  **Engine-side flush latency: 1 render cycle = 21.33 ms**, within the ≤ 100 ms budget
  of I3.
- Exact played-sample counter (I4): across the run, `played == pushed` exactly
  (4 096 + 4 096 = 8 192 samples; skipped 4 096; drain detection terminates).

Caveat: this is the engine-side (render callback) latency. In a live call the
hardware output buffer and output-device latency add on top (typically tens of ms;
AirPods more). M4's Audio Check must measure the audible end-to-end interrupt delay
and, if needed, shrink the render cycle (e.g. 256 frames = 10.7 ms).

## 4. Route changes (live; run and record)

The rebuild recipe from A6 is implemented in `prime-call-probe audio-spike
route-change`: on `AVAudioEngineConfigurationChange` it stops the engine, removes the
input tap, re-enables voice processing, re-installs the tap on the new format,
reconnects the source node, restarts, and prints a rebuild line; per-second capture
counts show whether input kept flowing.

Run (needs microphone permission; a macOS prompt appears on first run — run it from
a Terminal):

```bash
swift run prime-call-probe audio-spike route-change --seconds 30
```

During the 30 s window: unplug headphones, plug them back in, connect AirPods, switch
the default input/output device in System Settings. Record:

| Action | Rebuild line printed? | Format after rebuild | Capture resumed (+frames/s)? |
|---|---|---|---|
| _(fill in)_ | | | |

## 5. Speaker residual echo (live; run and record)

`prime-call-probe audio-spike speaker-echo` plays a 200 Hz → 6 kHz chirp for 8 s at
full scale on the current output device while capturing the **post-VPIO** microphone,
and reports per-500 ms RMS (dBFS) plus baseline (first 2 s of silence). This measures
the residual echo the VAD/STT path would actually hear after AEC.

Set the system output volume first, then run each of the three baselines
(microphone permission needed, as above):

```bash
# built-in speakers at 50% volume, then again at 100% volume
swift run prime-call-probe audio-spike speaker-echo --seconds 8
# headphones (same command, headphones selected as output)
swift run prime-call-probe audio-spike speaker-echo --seconds 8
```

Bluetooth HFP profile: with AirPods selected as both input and output during the run,
macOS switches the link to HFP (narrowband). Record the tap format the probe prints
(HFP shows a reduced sample rate) and whether AEC still holds — if the residual echo
floor collapses on HFP, treat HFP as half-duplex-only.

Record:

| Setup | Baseline mean dBFS | During-playback mean dBFS | Peak dBFS | Notes |
|---|---|---|---|---|
| Speakers 50% | | | | |
| Speakers 100% | | | | |
| Headphones | | | | |
| AirPods HFP | | | | |

## 6. Recommended starting barge-in thresholds (provisional)

Per A6 (two-stage, never raw RMS), until section 5's numbers say otherwise:

| Output device | Tentative duck | Confirmed flush | Notes |
|---|---|---|---|
| Headphones | 80 ms | 150 ms | VPIO still on; echo residual should be tiny |
| Speakers | 120 ms | 300 ms | Must clear the measured residual echo floor from section 5 |
| Bluetooth HFP | — | — | Decide after the HFP row; half-duplex fallback available |

Flush itself is not the bottleneck: engine-side it lands within one 21.33 ms render
cycle (section 3); the thresholds exist for the *acoustic/echo* side.

## 7. Follow-ups for M4 (AudioIO)

- Verify which of the 9 VPIO input channels carry the processed mic signal; switch
  `PCMConverter` from averaging mixdown to channel selection if needed (section 1).
- Measure audible end-to-end interrupt latency including hardware output buffer;
  consider a 256-frame render cycle if it exceeds the budget (section 3).
- Record the route-change and speaker-echo tables (sections 4–5) and tune the
  barge-in thresholds (section 6).
- Decide HFP handling (half-duplex vs. accept higher thresholds) from the HFP row.
