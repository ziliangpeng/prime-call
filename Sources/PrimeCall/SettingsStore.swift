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

/// How much the worker may do on its own while the user watches (soft gate).
public enum SoftGateMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case askBeforeWrite
    case readOnly
    case full

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .askBeforeWrite: "Ask before write"
        case .readOnly: "Read-only"
        case .full: "Full"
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

// MARK: - Store

/// User settings (issue #17 Part 1). Non-secret settings persist in an injectable
/// `UserDefaults`; the API key persists ONLY in the injected `KeychainSecretStore`
/// and is never written to `UserDefaults`. There are no default endpoints and no
/// default keys: a fresh install starts with everything unconfigured.
@MainActor @Observable
public final class SettingsStore {
    public enum Key {
        public static let provider = "settings.provider"
        public static let baseURL = "settings.baseURL"
        public static let model = "settings.model"
        public static let softGateMode = "settings.softGateMode"
    }

    /// The Keychain account the API key is stored under.
    public static let apiKeyAccount = "api-key"

    private let defaults: UserDefaults
    private let keychain: any KeychainSecretStore
    private let audioChecker: @Sendable () async throws -> String

    public var provider: SettingsProvider {
        didSet { defaults.set(provider.rawValue, forKey: Key.provider) }
    }

    /// Raw base-URL text; validated on demand via `validatedBaseURL`.
    public var baseURLText: String {
        didSet { defaults.set(baseURLText, forKey: Key.baseURL) }
    }

    public var model: String {
        didSet { defaults.set(model, forKey: Key.model) }
    }

    public var softGateMode: SoftGateMode {
        didSet { defaults.set(softGateMode.rawValue, forKey: Key.softGateMode) }
    }

    public private(set) var audioCheck: AudioCheckStatus = .notRun

    public init(
        defaults: UserDefaults = .standard,
        keychain: any KeychainSecretStore = SecurityFrameworkKeychainStore(),
        audioChecker: (@Sendable () async throws -> String)? = nil
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.audioChecker = audioChecker ?? { AudioIO.smoke() }
        provider = defaults.string(forKey: Key.provider).flatMap(SettingsProvider.init(rawValue:))
            ?? .t1TextForeground
        baseURLText = defaults.string(forKey: Key.baseURL) ?? ""
        model = defaults.string(forKey: Key.model) ?? ""
        softGateMode = defaults.string(forKey: Key.softGateMode).flatMap(SoftGateMode.init(rawValue:))
            ?? .askBeforeWrite
    }

    public var validatedBaseURL: BaseURLValidation {
        SettingsStore.validateBaseURL(baseURLText)
    }

    /// Accepts generic http(s)/ws(s) URLs with a host; anything else is invalid
    /// with a reason shown next to the field.
    public static func validateBaseURL(_ text: String) -> BaseURLValidation {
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

    // MARK: API key (Keychain only, never UserDefaults)

    public func apiKey() -> String? {
        try? keychain.read(account: Self.apiKeyAccount)
    }

    public func setAPIKey(_ secret: String) throws {
        try keychain.save(secret, forAccount: Self.apiKeyAccount)
    }

    public func clearAPIKey() throws {
        try keychain.delete(account: Self.apiKeyAccount)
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
