import Foundation
import Testing

import CallCore
import DaemonKit

@testable import PrimeCall

// MARK: - Fixtures

private func makeDefaults() -> UserDefaults {
    UserDefaults(suiteName: "settings-voice-wiring-\(UUID().uuidString)")!
}

/// A fresh temp directory for one test's config file.
private func makeConfigDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("settings-voice-wiring-\(UUID().uuidString)", isDirectory: true)
}

private func configURL(in directory: URL) -> URL {
    directory.appendingPathComponent("config.json")
}

private func writeConfig(_ json: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(json.utf8).write(to: url)
}

private func absentConfigURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("absent-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("config.json")
}

/// A fully-populated synthetic config file (example.com only — zero real
/// endpoints, P5 hygiene).
private let fullConfigJSON = """
    {
      "provider": "f2-http",
      "baseURL": "https://api.example.com/v1",
      "model": "example-model",
      "voice": "example-voice",
      "apiKey": "file-secret",
      "softGateMode": "read-only"
    }
    """

/// Mock foreground with a real audio loop for the offline controller test:
/// typed-as-speech plus `sendUserAudio`, whose reply streams playback frames
/// into the wiring BEFORE the coordinator has opened the Floor epoch (the
/// exact race the wiring's pending-frame buffer exists for).
private final class AudioLoopMockForeground: TypedSpeechForegroundVoice, AudioForegroundVoice, @unchecked Sendable {
    let providerID = "audio-loop-mock"
    let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: false
    )

    private let lock = NSLock()
    private let channel: ForegroundEventChannel
    private let wiring: VoiceAudioWiring
    private var submissions: [Data] = []

    init(channel: ForegroundEventChannel, wiring: VoiceAudioWiring) {
        self.channel = channel
        self.wiring = wiring
    }

    /// Synchronous scoped locking (NSLock is unavailable inside async
    /// contexts under Swift 6 concurrency checking).
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var audioSubmissions: [Data] {
        withLock { submissions }
    }

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        channel.send(.connected(providerID: providerID))
    }

    func stop() async {
        channel.send(.disconnected(reason: nil))
    }

    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {}

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {}

    func truncate(utteranceID: UtteranceID) async throws {}

    @discardableResult
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        UtteranceID("typed-mock")
    }

    @discardableResult
    func sendUserAudio(_ pcm24k: Data) async throws -> UtteranceID {
        withLock { submissions.append(pcm24k) }
        let utteranceID = UtteranceID("spoken-mock")
        channel.send(.userSpeechFinal(utteranceID: utteranceID, transcript: "spoken"))
        channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk))
        // 2400 samples @ 24 kHz = 100 ms of playback, enqueued before the
        // coordinator processed `agentSpeechStarted` (pending-buffer path).
        _ = wiring.enqueue(
            utteranceID: utteranceID,
            pcm: Array(repeating: Int16(9000), count: 2400)
        )
        channel.send(.agentSpeechDelta(utteranceID: utteranceID, text: "On it."))
        channel.send(.agentSpeechEnded(utteranceID: utteranceID))
        return utteranceID
    }
}

// MARK: - Tests

/// Settings → Voice wiring tests (issue: production Voice settings): config
/// file loading and precedence, base-URL normalization, unconfigured UX, the
/// three-provider factory, and the offline mic → provider → playback loop.
/// Everything is synthetic (example.com endpoints) and hermetic (temp config
/// files, injected empty environment).
@MainActor
@Suite
struct SettingsVoiceWiringTests {

    private func makeStore(
        configURL: URL,
        defaults: UserDefaults = makeDefaults(),
        environment: [String: String] = [:]
    ) -> SettingsStore {
        SettingsStore(
            defaults: defaults,
            configFileURL: configURL,
            environment: { environment }
        )
    }

    // MARK: Config file loading

    @Test func configFileLoadsIntoSettings() throws {
        let directory = makeConfigDirectory()
        let url = configURL(in: directory)
        try writeConfig(fullConfigJSON, to: url)

        let store = makeStore(configURL: url)

        #expect(store.provider == .f2HTTP)
        #expect(store.baseURLText == "https://api.example.com/v1")
        #expect(store.model == "example-model")
        #expect(store.voiceName == "example-voice")
        #expect(store.softGateMode == .readOnly)
        #expect(store.apiKey() == "file-secret")
        #expect(store.configFilePath == url.path)
    }

    @Test func configFileAPIKeyNeverReachesUserDefaults() throws {
        let directory = makeConfigDirectory()
        let url = configURL(in: directory)
        try writeConfig(fullConfigJSON, to: url)
        let defaults = makeDefaults()

        let store = makeStore(configURL: url, defaults: defaults)
        // An edit persists the non-secret fields to the config file; the API
        // key must never appear in any UserDefaults value.
        store.model = "edited-model"

        for (key, value) in defaults.dictionaryRepresentation() {
            if let text = value as? String, text.contains("file-secret") {
                Issue.record("UserDefaults key '\(key)' contains the config file API key")
            }
        }
        #expect(store.apiKey() == "file-secret")
    }

    @Test func editsPersistToConfigFileWithOwnerOnlyPermissions() throws {
        let directory = makeConfigDirectory()
        let url = configURL(in: directory)

        let store = makeStore(configURL: url)
        store.provider = .f1Realtime
        store.baseURLText = "https://api.example.com/v1"
        store.model = "example-model"
        store.voiceName = "example-voice"
        store.softGateMode = .full

        // Owner-only file (0600) inside an owner-only directory (0700).
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((fileAttributes[.posixPermissions] as? Int) == 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((directoryAttributes[.posixPermissions] as? Int) == 0o700)

        // A fresh store over the same file reads everything back.
        let reloaded = makeStore(configURL: url)
        #expect(reloaded.provider == .f1Realtime)
        #expect(reloaded.baseURLText == "https://api.example.com/v1")
        #expect(reloaded.model == "example-model")
        #expect(reloaded.voiceName == "example-voice")
        #expect(reloaded.softGateMode == .full)

        // Saving the API key writes it to the file (never UserDefaults).
        try store.setAPIKey("saved-secret")
        #expect(makeStore(configURL: url).apiKey() == "saved-secret")
        try store.clearAPIKey()
        #expect(makeStore(configURL: url).apiKey() == nil)
    }

    @Test func invalidConfigFileIsIgnoredAndLegacyDefaultsLoad() throws {
        let url = configURL(in: makeConfigDirectory())
        try writeConfig("{ not valid json", to: url)
        let defaults = makeDefaults()
        defaults.set("https://legacy.example.com/v1", forKey: SettingsStore.Key.baseURL)
        defaults.set("legacy-model", forKey: SettingsStore.Key.model)

        let store = makeStore(configURL: url, defaults: defaults)

        // The invalid file is ignored (not fatal); legacy values still load.
        #expect(store.baseURLText == "https://legacy.example.com/v1")
        #expect(store.model == "legacy-model")
    }

    // MARK: Environment fallback and precedence

    @Test func environmentFallsBackWhenFileAndDefaultsAreEmpty() throws {
        let store = makeStore(
            configURL: absentConfigURL(),
            environment: [
                "PRIME_CALL_LLM_URL": "https://api.example.com/v1",
                "PRIME_CALL_LLM_MODEL": "env-model",
                "PRIME_CALL_API_KEY": "env-secret",
            ]
        )

        #expect(store.baseURLText == "https://api.example.com/v1")
        #expect(store.model == "env-model")
        #expect(store.apiKey() == "env-secret")

        let resolved = VoiceRuntime.resolve(settings: store)
        #expect(resolved != nil)
        #expect(resolved?.model == "env-model")
        #expect(resolved?.apiKey == "env-secret")
    }

    @Test func configFileTakesPrecedenceOverEnvironment() throws {
        let url = configURL(in: makeConfigDirectory())
        try writeConfig(fullConfigJSON, to: url)

        let store = makeStore(
            configURL: url,
            environment: [
                "PRIME_CALL_LLM_URL": "https://other.example.com/v1",
                "PRIME_CALL_LLM_MODEL": "env-model",
                "PRIME_CALL_API_KEY": "env-secret",
            ]
        )

        #expect(store.baseURLText == "https://api.example.com/v1")
        let resolved = VoiceRuntime.resolve(settings: store)
        #expect(resolved?.apiBase.absoluteString == "https://api.example.com/v1")
        #expect(resolved?.model == "example-model")
        #expect(resolved?.apiKey == "file-secret")
    }

    // MARK: Base-URL normalization (OpenAI-compatible)

    @Test func chatCompletionsURLNormalization() throws {
        let n = VoiceEndpointNormalization.self

        // An API base gets /chat/completions appended.
        let appended = try #require(n.chatCompletionsURL(from: "https://api.example.com/v1"))
        #expect(appended.absoluteString == "https://api.example.com/v1/chat/completions")

        // A trailing slash is handled.
        let slashed = try #require(n.chatCompletionsURL(from: "https://api.example.com/v1/"))
        #expect(slashed.absoluteString == "https://api.example.com/v1/chat/completions")

        // A full /chat/completions URL passes through unchanged.
        let full = try #require(n.chatCompletionsURL(from: "https://api.example.com/v1/chat/completions"))
        #expect(full.absoluteString == "https://api.example.com/v1/chat/completions")
        let fullSlashed = try #require(
            n.chatCompletionsURL(from: "https://api.example.com/v1/chat/completions/")
        )
        #expect(fullSlashed.absoluteString == "https://api.example.com/v1/chat/completions")

        // Garbage is rejected.
        #expect(n.chatCompletionsURL(from: "not a url at all") == nil)
        #expect(n.chatCompletionsURL(from: "ftp://api.example.com") == nil)
    }

    @Test func audioServiceURLsDeriveFromTheAPIBase() throws {
        let n = VoiceEndpointNormalization.self

        let stt = try #require(n.transcriptionsURL(from: "https://api.example.com/v1"))
        #expect(stt.absoluteString == "https://api.example.com/v1/audio/transcriptions")
        let tts = try #require(n.speechURL(from: "https://api.example.com/v1"))
        #expect(tts.absoluteString == "https://api.example.com/v1/audio/speech")

        // Even when the user entered a full /chat/completions URL.
        let sttFromFull = try #require(
            n.transcriptionsURL(from: "https://api.example.com/v1/chat/completions")
        )
        #expect(sttFromFull.absoluteString == "https://api.example.com/v1/audio/transcriptions")
        let ttsFromFull = try #require(
            n.speechURL(from: "https://api.example.com/v1/chat/completions")
        )
        #expect(ttsFromFull.absoluteString == "https://api.example.com/v1/audio/speech")
    }

    @Test func realtimeEndpointSchemeMapping() throws {
        let https = try #require(VoiceRuntime.realtimeEndpoint(from: "https://api.example.com/realtime"))
        #expect(https.absoluteString == "wss://api.example.com/realtime")
        let http = try #require(VoiceRuntime.realtimeEndpoint(from: "http://api.example.com/realtime"))
        #expect(http.absoluteString == "ws://api.example.com/realtime")
        let wss = try #require(VoiceRuntime.realtimeEndpoint(from: "wss://api.example.com/realtime"))
        #expect(wss.absoluteString == "wss://api.example.com/realtime")
    }

    // MARK: Resolution + provider factory

    @Test func resolvedConfigurationDerivesAllEndpoints() throws {
        let url = configURL(in: makeConfigDirectory())
        try writeConfig(fullConfigJSON, to: url)
        let store = makeStore(configURL: url)

        let resolved = try #require(VoiceRuntime.resolve(settings: store))
        #expect(resolved.provider == .f2HTTP)
        #expect(resolved.chatURL.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(resolved.transcriptionsURL.absoluteString == "https://api.example.com/v1/audio/transcriptions")
        #expect(resolved.speechURL.absoluteString == "https://api.example.com/v1/audio/speech")
        #expect(resolved.realtimeEndpoint.absoluteString == "wss://api.example.com/v1")
        #expect(resolved.voice == "example-voice")

        // Unconfigured (no URL anywhere): resolution reports nil, which the
        // UI maps to opening Settings instead of a raw error.
        #expect(VoiceRuntime.resolve(settings: makeStore(configURL: absentConfigURL())) == nil)
    }

    @Test func factorySelectsTheConfiguredProvider() throws {
        let cases: [(SettingsProvider, String)] = [
            (.t1TextForeground, "t1-text-foreground"),
            (.f1Realtime, "f1-realtime"),
            (.f2HTTP, "f2-http"),
        ]
        for (provider, expectedID) in cases {
            let url = configURL(in: makeConfigDirectory())
            try writeConfig("""
            {
              "provider": "\(provider.rawValue)",
              "baseURL": "https://api.example.com/v1",
              "model": "example-model",
              "voice": "example-voice"
            }
            """, to: url)
            let store = makeStore(configURL: url)
            let resolved = try #require(VoiceRuntime.resolve(settings: store))

            // Building a provider opens no sockets (transports connect only
            // on start/first request), so each dialect is selectable cleanly.
            let foreground = try VoiceRuntime.makeForegroundProvider(
                configuration: resolved,
                instructions: "instructions",
                channel: ForegroundEventChannel(),
                audio: nil
            )
            #expect(foreground.providerID == expectedID)
        }
    }

    // MARK: Controller wiring

    @Test func unconfiguredControllerReportsNeedsConfiguration() async throws {
        // No-op when the developer machine exports PRIME_CALL_*.
        guard VoiceModeEnvironment.chatEndpoint() == nil else { return }
        let settings = makeStore(configURL: absentConfigURL())
        let voice = VoiceModeController.live(
            sessionID: SessionID("session-alpha"),
            service: FakeTextDaemon(),
            settings: settings
        )

        #expect(voice.needsConfiguration)
        await voice.requestVoiceMode(externalSession: false)

        // The UI opens Settings on the notice; no raw env-var error surfaces.
        #expect(!voice.isVoiceActive)
        #expect(voice.pendingConfigurationNotice)
        #expect(voice.lastError == nil)
    }

    @Test func configuredControllerEntersVoiceWithConfigFileSettings() async throws {
        let url = configURL(in: makeConfigDirectory())
        try writeConfig("""
        {
          "provider": "t1-text-foreground",
          "baseURL": "https://api.example.com/v1",
          "model": "example-model"
        }
        """, to: url)
        let settings = makeStore(configURL: url)
        let daemon = FakeTextDaemon()
        let voice = VoiceModeController.live(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            settings: settings
        )

        #expect(!voice.needsConfiguration)
        await voice.start()
        await daemon.emit(.connected)
        await voice.requestVoiceMode(externalSession: false)
        let active = await waitUntil { voice.isVoiceActive }
        #expect(active)
        // The T1 provider was built from the config file's URL + model.
        #expect(voice.providerID == "t1-text-foreground")
        #expect(voice.lastError == nil)

        await voice.endVoiceMode()
        let exited = await waitUntil {
            if case .text = voice.mode { return true }
            return false
        }
        #expect(exited)
    }

    // MARK: Offline mic → provider → playback loop

    @Test func offlineAudioLoopWiresMicPlaybackAndCleanExit() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        var mock: AudioLoopMockForeground?
        let voice = VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            settings: nil,
            audio: wiring,
            makeForeground: { _, channel in
                let foreground = AudioLoopMockForeground(channel: channel, wiring: wiring)
                mock = foreground
                return foreground
            }
        )
        // This test exercises the hands-free VAD loop; push-to-talk is now the
        // default input mode, so pin the mode explicitly.
        voice.inputMode = .handsFree
        await voice.start()
        await daemon.emit(.connected)
        await voice.requestVoiceMode(externalSession: false)
        let active = await waitUntil { voice.isVoiceActive }
        #expect(active)
        #expect(voice.providerID == "audio-loop-mock")

        // 10 ms frames: 440 Hz "speech" then near-silence, like the AudioIO
        // tests. Three loud frames cross the 30 ms onset window; 700 ms of
        // silence crosses the 600 ms hangover and ends the utterance.
        func speechFrame(_ amplitude: Double) -> [Int16] {
            (0..<240).map { i in
                Int16(amplitude * 32768 * sin(2 * .pi * 440 * Double(i) / 24_000))
            }
        }
        func quietFrame() -> [Int16] {
            (0..<240).map { _ in Int16(8) }
        }

        for _ in 0..<3 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        for _ in 0..<80 { wiring.pipeline.ingestCapturedFrame(quietFrame()) }

        // VAD speechEnded -> the buffered mic PCM reached the provider.
        let submitted = await waitUntil(timeout: 6) { !(mock?.audioSubmissions.isEmpty ?? true) }
        #expect(submitted)
        let pcm = mock?.audioSubmissions.first ?? Data()
        #expect(pcm.count > 0, "captured mic PCM reached sendUserAudio")

        // The agent reply's playback frames (buffered before the epoch
        // opened) drain through the pipeline: render until the floor reopens
        // (I4 delivered), and the rendered output carries real audio.
        var rendered: [Float32] = []
        let drained = await waitUntil(timeout: 6) {
            if voice.floorBadge == .open { return true }
            // Drive the playback feeder explicitly so the drain does not
            // depend on the background 10 ms tick (issue #34 test hygiene).
            wiring.feed()
            rendered.append(contentsOf: (try? wiring.pipeline.renderCycle()) ?? [])
            return false
        }
        #expect(drained, "playbackDrained reopened the floor (I4)")
        #expect(rendered.contains { abs($0) > 0.1 }, "the agent reply actually played")

        // Exiting Voice Mode stops capture at once (I11): fed mic frames no
        // longer reach the analysis chain, so nothing more is emitted.
        let emittedAtExit = wiring.pipeline.emittedEventCount
        await voice.endVoiceMode()
        let exited = await waitUntil {
            if case .text = voice.mode { return true }
            return false
        }
        #expect(exited)
        for _ in 0..<20 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(
            wiring.pipeline.emittedEventCount == emittedAtExit,
            "capture stopped on exit — no VAD events after leaving Voice Mode"
        )
        #expect(voice.invariantViolations.isEmpty)
    }

    @Test("F2 per-stage sttModel and ttsModel load from config.json and fall back to model when omitted")
    func f2PerStageModelOverridesAndFallback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prime-call-f2-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfgURL = dir.appendingPathComponent("config.json")
        let json = """
        {
          "provider": "f2-http",
          "baseURL": "https://api.example.com/v1",
          "model": "chat-fast",
          "sttModel": "stt-transcribe",
          "ttsModel": "tts-flash",
          "voice": "alloy"
        }
        """
        try json.data(using: .utf8)!.write(to: cfgURL)

        let defaults = UserDefaults(suiteName: "prime-call-test-\(UUID().uuidString)")!
        let store = SettingsStore(defaults: defaults, configFileURL: cfgURL, environment: { [:] })
        let resolved = try #require(VoiceRuntime.resolve(settings: store))
        #expect(resolved.provider == .f2HTTP)
        #expect(resolved.model == "chat-fast")
        #expect(resolved.sttModel == "stt-transcribe")
        #expect(resolved.ttsModel == "tts-flash")

        // Clearing overrides falls back cleanly to `model`.
        store.sttModel = ""
        store.ttsModel = ""
        let fallback = try #require(VoiceRuntime.resolve(settings: store))
        #expect(fallback.sttModel == "chat-fast")
        #expect(fallback.ttsModel == "chat-fast")
    }
}
