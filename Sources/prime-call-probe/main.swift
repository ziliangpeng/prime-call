import Foundation

import AudioIO
import CallCore
import DaemonKit
import VoiceProviders

// CLI entrypoint for live spikes (S1-S3) and deterministic ledger/sidecar replay
// (requirements A1, A7). Only the scaffold smoke checks exist so far.

let args = Set(CommandLine.arguments.dropFirst())

if args.contains("--help") || args.contains("-h") {
    print("""
    prime-call-probe - spike and replay CLI for Prime Call (scaffold)

    USAGE: prime-call-probe [--version] [--smoke]

    Options:
      --version   Print the CallCore version.
      --smoke     Print one line per linked module.
      --help      Show this help.
    """)
    exit(0)
}

if args.contains("--version") {
    print(CallCore.version)
    exit(0)
}

if args.contains("--smoke") || args.isEmpty {
    print(CallCore.version)
    print(DaemonKit.smoke())
    print(VoiceProviders.smoke())
    print(AudioIO.smoke())
    exit(0)
}

FileHandle.standardError.write("prime-call-probe: unknown option(s): \(args.sorted().joined(separator: " "))\n".data(using: .utf8)!)
exit(2)
