import Foundation

import AudioIO
import CallCore
import DaemonKit
import VoiceProviders

// CLI entrypoint for live spikes (S1-S3) and deterministic ledger/sidecar replay
// (requirements A1, A7). Scaffold smoke checks plus the Spike S1/S2/S3 probes.

let arguments = Array(CommandLine.arguments.dropFirst())

func printSmoke() {
    print(CallCore.version)
    print(DaemonKit.smoke())
    print(VoiceProviders.smoke())
    print(AudioIO.smoke())
}

switch arguments.first {
case "--help", "-h":
    print("""
    prime-call-probe - spike and replay CLI for Prime Call

    USAGE: prime-call-probe [--version] [--smoke]
           prime-call-probe daemon-spike [--socket <path>] [--model <p/m>] [--only <name>[,<name>...]]
           prime-call-probe realtime-spike [--model <id>] [--voice <name>] [--timeout <seconds>]
           prime-call-probe audio-spike <mode> [--seconds N]
           prime-call-probe voice-sim [--scripted | --live [options]]
           prime-call-probe replay <file.jsonl> | --builtin
           prime-call-probe e2e-call --turns-file <turns.json> [options]

    Options:
      --version   Print the CallCore version.
      --smoke     Print one line per linked module.
      daemon-spike
                  Run the Spike S1 daemon v7 protocol checks (issue #2) against the
                  local Prime Agent daemon. Creates and destroys its own throwaway
                  session. See `daemon-spike --help`.
      realtime-spike
                  Run the Spike S2 client-arbitration checks (issue #3) against an
                  OpenAI-Realtime compatible endpoint configured via PRIME_CALL_REALTIME_URL
                  and PRIME_CALL_API_KEY. See `realtime-spike --help`.
      audio-spike Spike S3 measurements (formats, flush, route-change, speaker-echo);
                  run 'prime-call-probe audio-spike' for the mode list.
      voice-sim   M3 typed-as-speech Voice Mode loop: deterministic offline trace
                  (--scripted, default) or a live run against the daemon and the
                  text-LLM foreground provider on a throwaway session (--live).
                  See 'prime-call-probe voice-sim' for options.
      replay      Deterministic JSONL replay through CallReducer + the I1-I15
                  invariant checker; exits 0 on zero violations, 1 otherwise.
                  'prime-call-probe replay --builtin' replays the built-in
                  self-check trace.
      e2e-call    Headless end-to-end voice call: real daemon session, real STT, chat
                  and TTS endpoint, spoken input via `say`, no microphone or speaker.
                  Writes summary.json, debug.jsonl and voice.jsonl. See 'e2e-call --help'.
      --help      Show this help.
    """)
    exit(0)

case "--version":
    print(CallCore.version)
    exit(0)

case nil, "--smoke":
    printSmoke()
    exit(0)

case "daemon-spike":
    exit(DaemonSpike.run(Array(arguments.dropFirst())))

case "realtime-spike":
    exit(await RealtimeSpike.run(Array(arguments.dropFirst())))

case "audio-spike":
    exit(AudioSpike.run(Array(arguments.dropFirst())))

case "voice-sim":
    exit(await VoiceSim.run(Array(arguments.dropFirst())))

case "e2e-call":
    exit(await E2ECall.run(Array(arguments.dropFirst())))

case "replay":
    exit(ReplayCommand.run(Array(arguments.dropFirst())))

default:
    FileHandle.standardError.write("prime-call-probe: unknown option(s): \(arguments.joined(separator: " "))\n".data(using: .utf8)!)
    exit(2)
}
