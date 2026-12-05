// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "prime-call",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure Swift core: no AVFoundation, no networking, injected clock only (requirements A1).
        .target(name: "CallCore"),
        .target(name: "DaemonKit", dependencies: ["CallCore"]),
        .target(name: "VoiceProviders", dependencies: ["CallCore"]),
        // The only module that will ever touch real-time audio (requirements A6).
        .target(name: "AudioIO", dependencies: ["CallCore"]),
        .executableTarget(
            name: "PrimeCall",
            dependencies: ["CallCore", "DaemonKit", "VoiceProviders", "AudioIO"]
        ),
        .executableTarget(
            name: "prime-call-probe",
            dependencies: ["CallCore", "DaemonKit", "VoiceProviders", "AudioIO"]
        ),
        .testTarget(
            name: "CallCoreTests",
            dependencies: ["CallCore"],
            resources: [.copy("Fixtures/Scenarios")]
        ),
        // Shared scripted `prime-agent.daemon` socket server for the daemon and
        // end-to-end tests (test support only; not a product).
        .target(name: "DaemonTestSupport", dependencies: ["DaemonKit"], path: "Tests/DaemonTestSupport"),
        .testTarget(name: "DaemonKitTests", dependencies: ["DaemonKit", "CallCore", "DaemonTestSupport"]),
        .testTarget(name: "VoiceProvidersTests", dependencies: ["VoiceProviders"]),
        .testTarget(name: "AudioIOTests", dependencies: ["AudioIO"]),
        // Tests the @MainActor view model against a scripted fake TextDaemonService;
        // the executable target itself is importable for testing, so the view model
        // lives next to the window code in Sources/PrimeCall/.
        .testTarget(
            name: "PrimeCallTests",
            dependencies: ["PrimeCall", "CallCore", "DaemonKit", "VoiceProviders", "DaemonTestSupport", "prime-call-probe"]
        ),
    ]
)
