import Testing
import Foundation

import CallCore

@testable import PrimeCall
@testable import prime_call_probe

// MARK: - M6: settings, keychain, speech marks, and replay (issue #17 Part 1)

@MainActor
@Suite
struct M6SettingsAndReplayTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "m6-settings-\(UUID().uuidString)")!
    }

    /// A config file location that does not exist, so tests stay hermetic
    /// regardless of the developer machine's own config file.
    private func absentConfigURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("m6-absent-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    // MARK: Keychain round-trip

    @Test func keychainRoundTrip() throws {
        let keychain = InMemoryKeychainStore()

        try keychain.save("alpha", forAccount: "api-key")
        #expect(try keychain.read(account: "api-key") == "alpha")

        // save replaces
        try keychain.save("beta", forAccount: "api-key")
        #expect(try keychain.read(account: "api-key") == "beta")

        // delete removes, and deleting a missing secret is not an error
        try keychain.delete(account: "api-key")
        #expect(try keychain.read(account: "api-key") == nil)
        try keychain.delete(account: "api-key")
        #expect(keychain.snapshot.isEmpty)
    }

    // MARK: API key never in UserDefaults

    @Test func apiKeyLivesOnlyInKeychain() throws {
        let defaults = makeDefaults()
        let keychain = InMemoryKeychainStore()
        let store = SettingsStore(
            defaults: defaults,
            keychain: keychain,
            configFileURL: absentConfigURL(),
            environment: { [:] }
        )

        try store.setAPIKey("unit-test-secret")

        // It round-trips through the store, and physically sits in the keychain.
        #expect(store.apiKey() == "unit-test-secret")
        #expect(keychain.snapshot[SettingsStore.apiKeyAccount] == "unit-test-secret")

        // And no value UserDefaults holds contains it.
        for (key, value) in defaults.dictionaryRepresentation() {
            if let text = value as? String, text.contains("unit-test-secret") {
                Issue.record("UserDefaults key '\(key)' contains the API key")
            }
        }

        try store.clearAPIKey()
        #expect(store.apiKey() == nil)
        #expect(keychain.snapshot[SettingsStore.apiKeyAccount] == nil)
    }

    // MARK: Settings persistence and zero defaults

    @Test func settingsPersistToConfigFileAndLegacyDefaultsStillLoad() throws {
        let configURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("m6-settings-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("config.json")
        // Legacy values (pre-config-file versions stored them in UserDefaults)
        // still load when the config file does not set a field.
        let defaults = makeDefaults()
        defaults.set("f1-realtime", forKey: SettingsStore.Key.provider)

        let store = SettingsStore(
            defaults: defaults,
            configFileURL: configURL,
            environment: { [:] }
        )
        #expect(store.provider == .f1Realtime)

        store.provider = .f2HTTP
        store.baseURLText = "https://api.example.com/v1"
        store.model = "example-model"
        store.voiceName = "example-voice"
        store.softGateMode = .readOnly

        // A fresh store over the same config file reads everything back; the
        // legacy defaults value no longer wins once the file sets the field.
        let reloaded = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: configURL,
            environment: { [:] }
        )
        #expect(reloaded.provider == .f2HTTP)
        #expect(reloaded.baseURLText == "https://api.example.com/v1")
        #expect(reloaded.model == "example-model")
        #expect(reloaded.voiceName == "example-voice")
        #expect(reloaded.softGateMode == .readOnly)
    }

    @Test func freshInstallStartsUnconfigured() {
        let store = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: absentConfigURL(),
            environment: { [:] }
        )

        // Zero default endpoints and zero default keys.
        #expect(store.baseURLText.isEmpty)
        #expect(store.model.isEmpty)
        #expect(store.apiKey() == nil)
        #expect(store.validatedBaseURL == .invalid("Base URL is empty."))
    }

    // MARK: URL validation

    @Test func baseURLValidation() {
        #expect(SettingsStore.validateBaseURL("https://api.example.com/v1") == .valid(URL(string: "https://api.example.com/v1")!))
        #expect(SettingsStore.validateBaseURL("wss://api.example.com/realtime") == .valid(URL(string: "wss://api.example.com/realtime")!))
        // Whitespace is trimmed.
        #expect(SettingsStore.validateBaseURL("  https://api.example.com  ") == .valid(URL(string: "https://api.example.com")!))

        if case .invalid = SettingsStore.validateBaseURL("") {} else {
            Issue.record("empty URL should be invalid")
        }
        if case .invalid = SettingsStore.validateBaseURL("api.example.com/v1") {} else {
            Issue.record("missing scheme should be invalid")
        }
        if case .invalid = SettingsStore.validateBaseURL("ftp://api.example.com") {} else {
            Issue.record("non-http(s)/ws(s) scheme should be invalid")
        }
        if case .invalid = SettingsStore.validateBaseURL("https://") {} else {
            Issue.record("missing host should be invalid")
        }
        if case .invalid = SettingsStore.validateBaseURL("not a url at all") {} else {
            Issue.record("garbage should be invalid")
        }
    }

    // MARK: Audio check status

    @Test func audioCheckRecordsOutcome() async {
        let passing = SettingsStore(
            defaults: makeDefaults(),
            keychain: InMemoryKeychainStore(),
            configFileURL: absentConfigURL(),
            audioChecker: { "audio ok" },
            environment: { [:] }
        )
        await passing.runAudioCheck()
        #expect(passing.audioCheck == .passed("audio ok"))

        struct Boom: Error {}
        let failing = SettingsStore(
            defaults: makeDefaults(),
            keychain: InMemoryKeychainStore(),
            configFileURL: absentConfigURL(),
            audioChecker: { throw Boom() },
            environment: { [:] }
        )
        await failing.runAudioCheck()
        if case .failed = failing.audioCheck {} else {
            Issue.record("a throwing checker should record a failure")
        }
    }

    // MARK: Speech mark projection

    @Test func speechMarkProjectionOrdersAndFilters() {
        let records: [VoiceSidecarRecord] = [
            .segmentStart(VoiceSidecarRecord.SegmentStart(
                segmentID: SegmentID("seg-1"),
                sessionID: SessionID("session-1"),
                reason: .initialEntry,
                startedAt: Timestamp(millisecondsSinceEpoch: 100)
            )),
            .latencyStamp(VoiceSidecarRecord.LatencyStamp(
                segmentID: SegmentID("seg-1"),
                utteranceID: UtteranceID("utt-1"),
                kind: .dispatchToAck,
                milliseconds: 42,
                at: Timestamp(millisecondsSinceEpoch: 150)
            )),
            .messageDelivery(VoiceSidecarRecord.MessageDelivery(
                messageID: MessageID("msg-1"),
                segmentID: SegmentID("seg-1"),
                delivery: .delivered,
                at: Timestamp(millisecondsSinceEpoch: 160)
            )),
            .userUtterance(VoiceSidecarRecord.UserUtterance(
                utteranceID: UtteranceID("fg-1"),
                segmentID: SegmentID("seg-1"),
                transcript: "Status please",
                disposition: .foregroundAnswered,
                at: Timestamp(millisecondsSinceEpoch: 200)
            )),
            .voiceOnlyMessage(VoiceSidecarRecord.VoiceOnlyMessage(
                segmentID: SegmentID("seg-1"),
                utteranceID: UtteranceID("fg-2"),
                kind: .smallTalk,
                text: "On it.",
                at: Timestamp(millisecondsSinceEpoch: 120)
            )),
            .segmentEnd(VoiceSidecarRecord.SegmentEnd(
                segmentID: SegmentID("seg-1"),
                reason: .userExit,
                endedAt: Timestamp(millisecondsSinceEpoch: 300)
            )),
        ]

        let marks = SpeechMarkProjection.project(records)

        // Latency stamps and delivery records never become marks.
        #expect(marks.count == 4)
        // Ordered by timestamp: segmentStart(100), voiceOnly(120), userUtterance(200), segmentEnd(300).
        #expect(marks.map(\.at.millisecondsSinceEpoch) == [100, 120, 200, 300])

        guard marks.count == 4 else { return }
        #expect(marks[0].kind == .segmentStart(reason: .initialEntry))
        #expect(marks[0].segmentID == SegmentID("seg-1"))
        #expect(marks[0].utteranceID == nil)

        #expect(marks[1].kind == .voiceOnlyMessage(kind: .smallTalk, text: "On it."))
        #expect(marks[1].utteranceID == UtteranceID("fg-2"))

        #expect(marks[2].kind == .userUtterance(transcript: "Status please", disposition: .foregroundAnswered))
        #expect(marks[2].utteranceID == UtteranceID("fg-1"))

        #expect(marks[3].kind == .segmentEnd(reason: .userExit))
        #expect(marks[3].segmentID == SegmentID("seg-1"))

        // Every mark has a unique, stable id.
        #expect(Set(marks.map(\.id)).count == marks.count)
    }

    @Test func speechMarkProjectionIsTotal() {
        // Every record kind is accepted, including an empty sidecar.
        #expect(SpeechMarkProjection.project([]).isEmpty)
        #expect(SpeechMarkProjection.project([
            .latencyStamp(VoiceSidecarRecord.LatencyStamp(
                segmentID: SegmentID("seg-1"),
                utteranceID: UtteranceID("utt-1"),
                kind: .drainToDelivered,
                milliseconds: 1,
                at: Timestamp(millisecondsSinceEpoch: 10)
            )),
        ]).isEmpty)
    }

    // MARK: Replay

    @Test func replayBuiltinTraceHasZeroViolations() throws {
        let summary = try ReplayCommand.runBuiltin()
        #expect(summary.events > 0)
        #expect(summary.violations.isEmpty)
        #expect(summary.exitCode == 0)
    }

    @Test func replayDecodesBothLineForms() throws {
        let friendly = #"{"t": 0, "worker": {"connected": {}}}"#
        let native = try JSONEncoder().encode(TimestampedEvent(
            at: Timestamp(millisecondsSinceEpoch: 5),
            event: .ui(.voiceModeRequested)
        ))
        let friendlyEvent = try ReplayCommand.decodeLine(friendly)
        #expect(friendlyEvent.at == Timestamp(millisecondsSinceEpoch: 0))
        guard case .worker(.connected) = friendlyEvent.event else {
            Issue.record("friendly form should decode the worker.connected event")
            return
        }
        let nativeEvent = try ReplayCommand.decodeLine(String(decoding: native, as: UTF8.self))
        #expect(nativeEvent == TimestampedEvent(at: Timestamp(millisecondsSinceEpoch: 5), event: .ui(.voiceModeRequested)))
    }

    @Test func replayRejectsBadLines() {
        #expect(throws: ReplayDecodeError.self) {
            try ReplayCommand.decodeLine(#"{"t": 0, "nosuch": {}}"#)
        }
    }
}
