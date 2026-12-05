import Foundation
import Observation

import AudioIO

// MARK: - Setting models

/// Which foreground provider Voice Mode talks to (issue #17 Part 1).
public enum SettingsProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case f1Realtime = "f1-realtime"
    case f2HTTP = "f2-http"
    case t1TextForeground = "t1-text-foreground"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .f1Realtime: "F1 — realtime voice (websocket)"
        case .f2HTTP: "F2 — HTTP voice"
        case .t1TextForeground: "T1 — text foreground (daemon)"
        }
    }
}

/// How Voice Mode captures microphone input (push-to-talk issue).
/// Raw values are the config-file schema's kebab-case form.
public enum VoiceInputMode: String, CaseIterable, Identifiable, Sendable, Codable {
    /// Hold Space (or the ⌥Space hotkey, or the on-screen button) to talk:
    /// the mic gate is closed otherwise, so laptop speakers and ambient
    /// alerts can never interrupt the agent.
    case pushToTalk = "push-to-talk"
    /// Hands-free: the mic gate stays open and the local VAD / barge-in
    /// chain drives the floor automatically.
    case handsFree = "hands-free"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pushToTalk: "Push-to-Talk (Hold Space)"
        case .handsFree: "Hands-Free (Auto VAD)"
        }
    }
}

/// How much the worker may do on its own while the user watches (soft gate).
/// Raw values are the config-file schema's kebab-case form.
public enum SoftGateMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case askBeforeWrite = "ask-before-write"
    case readOnly = "read-only"
    case full

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .askBeforeWrite: "Ask before write"
        case .readOnly: "Read-only"
        case .full: "Full"
        }
    }

    /// Tolerant decoder: accepts the schema's kebab-case values and the legacy
    /// camelCase form older versions stored in UserDefaults.
    public static func fromStoredValue(_ text: String) -> SoftGateMode? {
        if let mode = SoftGateMode(rawValue: text) {
            return mode
        }
        switch text {
        case "askBeforeWrite": return .askBeforeWrite
        case "readOnly": return .readOnly
        case "full": return .full
        default: return nil
        }
    }
}

/// Result of validating the generic base-URL text field.
public enum BaseURLValidation: Equatable, Sendable {
    case valid(URL)
    case invalid(String)
}

/// Outcome of the one-click Audio Check in settings.
public enum AudioCheckStatus: Equatable, Sendable {
    case notRun
    case running
    case passed(String)
    case failed(String)
}

// MARK: - Config file

/// The on-disk config file model: `~/.config/prime-call/config.json` by
/// default (overridable via `PRIME_CALL_CONFIG`). This file is the PRIMARY
/// store for voice settings and the API key, so a fresh checkout needs zero
/// setup and ad-hoc signed rebuilds never trigger macOS Keychain prompts.
/// Field names are the stable schema; the API key is written only here (with
/// owner-only permissions), never to `UserDefaults`.
struct VoiceConfigFile: Codable, Equatable, Sendable {
    var provider: String?
    var baseURL: String?
    var model: String?
    var sttModel: String?
    var ttsModel: String?
    var voice: String?
    var apiKey: String?
    var softGateMode: String?
    var inputMode: String?
    /// Debug event log (`debug.jsonl`) toggle; absent means ON (the default).
    var debugLog: Bool?
    /// Save each utterance sent to STT as a WAV; absent means OFF.
    var saveUtteranceAudio: Bool?

    /// Reads and decodes the file; `nil` when absent or not valid JSON (an
    /// invalid file is ignored, not fatal).
    static func load(from url: URL) -> VoiceConfigFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(VoiceConfigFile.self, from: data)
    }

    /// Writes the file with owner-only permissions (file 0600, directory
    /// 0700). Returns false on failure; the caller keeps working from memory.
    @discardableResult
    static func save(_ file: VoiceConfigFile, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(file) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [FileAttributeKey.posixPermissions: 0o700]
            )
            try data.write(to: url, options: .atomic)
            // The atomic temp file carries default permissions, so pin the
            // owner-only mode explicitly on the final file.
            try FileManager.default.setAttributes(
                [FileAttributeKey.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Store

/// User settings (issue #17 Part 1). The config file
/// `~/.config/prime-call/config.json` (overridable via `PRIME_CALL_CONFIG` or
/// an injected URL) is the primary store; legacy `UserDefaults` values still
/// load for fields the file does not set, and `PRIME_CALL_LLM_URL` /
/// `PRIME_CALL_LLM_MODEL` / `PRIME_CALL_API_KEY` act as the final fallback.
/// The API key lives only in the config file (or an explicitly injected
/// Keychain store — never `Security.framework` by default, so rebuilds never
/// trigger Keychain prompts) and is never written to `UserDefaults`. There
/// are no default endpoints and no default keys: a fresh install with no
/// config file and no environment starts fully unconfigured.
@MainActor @Observable
public final class SettingsStore {
    public enum Key {
        public static let provider = "settings.provider"
        public static let baseURL = "settings.baseURL"
        public static let model = "settings.model"
        public static let voice = "settings.voice"
        public static let softGateMode = "settings.softGateMode"
        public static let inputMode = "settings.inputMode"
        public static let debugLog = "settings.debugLog"
        public static let saveUtteranceAudio = "settings.saveUtteranceAudio"
    }

    /// The Keychain account used when an explicit Keychain store is injected.
    public static let apiKeyAccount = "api-key"

    /// Environment variable overriding the config file location.
    public static let configFileVariable = "PRIME_CALL_CONFIG"

    /// The config file location: an explicit URL, then `PRIME_CALL_CONFIG`,
    /// then the default `~/.config/prime-call/config.json` (paths derived from
    /// the home directory at runtime — nothing is hardcoded).
    public static func resolvedConfigFileURL(explicit: URL? = nil) -> URL {
        if let explicit { return explicit }
        if
            let path = ProcessInfo.processInfo.environment[configFileVariable],
            !path.isEmpty
        {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("prime-call", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    private let defaults: UserDefaults
    /// Optional explicit secret store (tests, or callers that opt in to the
    /// Keychain). `nil` — the default — keeps the API key in the config file.
    private let keychain: (any KeychainSecretStore)?
    private let configFileURL: URL
    private let audioChecker: @Sendable () async throws -> String
    private let environment: () -> [String: String]
    /// The config file as last read/written (empty when absent or invalid).
    private var configFile: VoiceConfigFile

    public var provider: SettingsProvider {
        didSet { persist() }
    }

    /// Raw base-URL text; validated on demand via `validatedBaseURL`.
    public var baseURLText: String {
        didSet { persist() }
    }

    public var model: String {
        didSet { persist() }
    }

    /// Optional F2 speech-to-text model override; falls back to `model` when empty.
    public var sttModel: String {
        didSet { persist() }
    }

    /// Optional F2 text-to-speech model override; falls back to `model` when empty.
    public var ttsModel: String {
        didSet { persist() }
    }

    /// TTS voice name for the F1/F2 providers; empty when unset.
    public var voiceName: String {
        didSet { persist() }
    }

    public var softGateMode: SoftGateMode {
        didSet { persist() }
    }

    /// How Voice Mode captures the microphone (push-to-talk by default).
    public var inputMode: VoiceInputMode {
        didSet { persist() }
    }

    /// Whether Voice Mode writes the `debug.jsonl` event log (default ON).
    /// The voice sidecar (`voice.jsonl`) is always written regardless.
    public var debugLogEnabled: Bool {
        didSet { persist() }
    }

    /// Whether each utterance sent to STT is saved as a WAV next to the
    /// logs (default OFF — opt-in, the audio stays on this machine only).
    public var saveUtteranceAudio: Bool {
        didSet { persist() }
    }

    public private(set) var audioCheck: AudioCheckStatus = .notRun

    /// Where the config file lives, shown as a hint in the Settings UI.
    public var configFilePath: String { configFileURL.path }

    public init(
        defaults: UserDefaults = .standard,
        keychain: (any KeychainSecretStore)? = nil,
        configFileURL: URL? = nil,
        audioChecker: (@Sendable () async throws -> String)? = nil,
        environment: (() -> [String: String])? = nil
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.configFileURL = SettingsStore.resolvedConfigFileURL(explicit: configFileURL)
        self.audioChecker = audioChecker ?? { AudioIO.smoke() }
        self.environment = environment ?? { ProcessInfo.processInfo.environment }
        let configFile = VoiceConfigFile.load(from: self.configFileURL) ?? VoiceConfigFile()
        self.configFile = configFile

        // Per-field resolution: config file (primary) -> legacy UserDefaults ->
        // environment variables.
        let environment = self.environment()
        provider = configFile.provider.flatMap(SettingsProvider.init(rawValue:))
            ?? defaults.string(forKey: Key.provider).flatMap(SettingsProvider.init(rawValue:))
            ?? .t1TextForeground
        baseURLText = configFile.baseURL
            ?? defaults.string(forKey: Key.baseURL)
            ?? environment[VoiceModeEnvironment.llmURLVariable]
            ?? ""
        model = configFile.model
            ?? defaults.string(forKey: Key.model)
            ?? environment[VoiceModeEnvironment.llmModelVariable]
            ?? ""
        sttModel = configFile.sttModel ?? ""
        ttsModel = configFile.ttsModel ?? ""
        voiceName = configFile.voice
            ?? defaults.string(forKey: Key.voice)
            ?? ""
        softGateMode = configFile.softGateMode.flatMap(SoftGateMode.fromStoredValue)
            ?? defaults.string(forKey: Key.softGateMode).flatMap(SoftGateMode.fromStoredValue)
            ?? .askBeforeWrite
        inputMode = configFile.inputMode.flatMap(VoiceInputMode.init(rawValue:))
            ?? defaults.string(forKey: Key.inputMode).flatMap(VoiceInputMode.init(rawValue:))
            ?? .pushToTalk
        debugLogEnabled = configFile.debugLog
            ?? (defaults.object(forKey: Key.debugLog) as? Bool)
            ?? true
        saveUtteranceAudio = configFile.saveUtteranceAudio
            ?? (defaults.object(forKey: Key.saveUtteranceAudio) as? Bool)
            ?? false
    }

    public var validatedBaseURL: BaseURLValidation {
        SettingsStore.validateBaseURL(baseURLText)
    }

    /// Accepts generic http(s)/ws(s) URLs with a host; anything else is invalid
    /// with a reason shown next to the field.
    public nonisolated static func validateBaseURL(_ text: String) -> BaseURLValidation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid("Base URL is empty.")
        }
        guard let url = URL(string: trimmed) else {
            return .invalid("Not a valid URL.")
        }
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme) else {
            return .invalid("The scheme must be http, https, ws, or wss.")
        }
        guard let host = url.host, !host.isEmpty else {
            return .invalid("The URL is missing a host.")
        }
        return .valid(url)
    }

    // MARK: API key (config file or injected Keychain, never UserDefaults)

    /// The effective API key: config file, then an injected Keychain store,
    /// then `PRIME_CALL_API_KEY`. `nil` when none is set.
    public func apiKey() -> String? {
        if let fileKey = configFile.apiKey, !fileKey.isEmpty {
            return fileKey
        }
        if
            let keychain,
            let stored = try? keychain.read(account: Self.apiKeyAccount),
            !stored.isEmpty
        {
            return stored
        }
        let environmentKey = environment()[VoiceModeEnvironment.apiKeyVariable] ?? ""
        return environmentKey.isEmpty ? nil : environmentKey
    }

    /// Saves the API key. With an injected Keychain store it goes there (and
    /// only there); otherwise it is written to the config file with 0600
    /// permissions. Never written to `UserDefaults`.
    public func setAPIKey(_ secret: String) throws {
        if let keychain {
            try keychain.save(secret, forAccount: Self.apiKeyAccount)
            return
        }
        configFile.apiKey = secret.isEmpty ? nil : secret
        VoiceConfigFile.save(configFile, to: configFileURL)
    }

    /// Removes the saved API key (config file, or the injected Keychain store).
    public func clearAPIKey() throws {
        if let keychain {
            try keychain.delete(account: Self.apiKeyAccount)
            return
        }
        configFile.apiKey = nil
        VoiceConfigFile.save(configFile, to: configFileURL)
    }

    // MARK: Persistence (config file)

    /// Writes the non-secret fields to the config file on every edit. Empty
    /// values are stored as absent fields, so clearing a field lets the
    /// fallbacks (legacy defaults, environment) apply again. An environment-
    /// derived API key is never copied into the file.
    private func persist() {
        configFile.provider = provider.rawValue
        configFile.baseURL = baseURLText.isEmpty ? nil : baseURLText
        configFile.model = model.isEmpty ? nil : model
        configFile.sttModel = sttModel.isEmpty ? nil : sttModel
        configFile.ttsModel = ttsModel.isEmpty ? nil : ttsModel
        configFile.voice = voiceName.isEmpty ? nil : voiceName
        configFile.softGateMode = softGateMode.rawValue
        configFile.inputMode = inputMode.rawValue
        configFile.debugLog = debugLogEnabled
        configFile.saveUtteranceAudio = saveUtteranceAudio
        VoiceConfigFile.save(configFile, to: configFileURL)
    }

    // MARK: Audio Check

    /// Runs the injected audio checker and records the outcome. The default
    /// checker reports the `AudioIO` smoke line, which verifies the audio module
    /// is linked and reachable.
    public func runAudioCheck() async {
        audioCheck = .running
        do {
            let summary = try await audioChecker()
            audioCheck = .passed(summary)
        } catch {
            audioCheck = .failed(error.localizedDescription)
        }
    }
}
