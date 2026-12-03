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
        .testTarget(name: "DaemonKitTests", dependencies: ["DaemonKit", "CallCore"]),
        .testTarget(name: "VoiceProvidersTests", dependencies: ["VoiceProviders"]),
        .testTarget(name: "AudioIOTests", dependencies: ["AudioIO"]),
    ]
)
