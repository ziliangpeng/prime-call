import AppKit
import SwiftUI

import CallCore

/// Settings sheet (issue #17 Part 1): provider picker, generic base URL, model,
/// and TTS voice, API key, soft-gate mode, and the Audio Check status button.
/// Everything persists to the local config file (owner-only permissions); the
/// API key never touches `UserDefaults`.
@MainActor
public struct SettingsView: View {
    @Bindable private var store: SettingsStore
    /// Shown when the sheet opened because Voice Mode was requested while
    /// unconfigured.
    private let showsConfigurationBanner: Bool

    @State private var apiKeyDraft: String
    @State private var apiKeyNote: String?

    public init(store: SettingsStore, showsConfigurationBanner: Bool = false) {
        self.store = store
        self.showsConfigurationBanner = showsConfigurationBanner
        _apiKeyDraft = State(initialValue: store.apiKey() ?? "")
    }

    public var body: some View {
        Form {
            if showsConfigurationBanner {
                configurationBanner
            }
            providerSection
            endpointSection
            apiKeySection
            voiceInputSection
            softGateSection
            debugSection
            audioCheckSection
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 420)
    }

    private var configurationBanner: some View {
        Section {
            Label(
                "Configure your Voice provider URL and model to start Voice Mode.",
                systemImage: "waveform.badge.exclamationmark"
            )
            .font(.callout)
            .padding(.vertical, 4)
        }
    }

    private var providerSection: some View {
        Section("Provider") {
            Picker("Provider", selection: $store.provider) {
                ForEach(SettingsProvider.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }
        }
    }

    private var endpointSection: some View {
        Section {
            TextField("Base URL (for example https://api.example.com/v1)", text: $store.baseURLText)
            if case .invalid(let reason) = store.validatedBaseURL, !store.baseURLText.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            TextField("Model (Chat / Realtime)", text: $store.model)
            if store.provider == .f2HTTP {
                TextField("STT model (optional override)", text: $store.sttModel)
                TextField("TTS model (optional override)", text: $store.ttsModel)
            }
            TextField("TTS voice (F1/F2)", text: $store.voiceName)
        } header: {
            Text("Endpoint")
        } footer: {
            Text("The base URL may be an API base (…/v1) or a full /chat/completions URL; chat, transcription, and speech endpoints are derived from it. Settings persist to the config file at \(store.configFilePath).")
        }
    }

    private var apiKeySection: some View {
        Section {
            SecureField("API key", text: $apiKeyDraft)
            HStack {
                Button("Save API Key") {
                    do {
                        try store.setAPIKey(apiKeyDraft)
                        apiKeyNote = apiKeyDraft.isEmpty ? "Key removed." : "Key saved to config file."
                    } catch {
                        apiKeyNote = "Save error: \(error.localizedDescription)"
                    }
                }
                .disabled(apiKeyDraft == (store.apiKey() ?? ""))
                Button("Remove") {
                    do {
                        try store.clearAPIKey()
                        apiKeyDraft = ""
                        apiKeyNote = "Key removed."
                    } catch {
                        apiKeyNote = "Keychain error: \(error.localizedDescription)"
                    }
                }
                .disabled(store.apiKey() == nil)
            }
            if let apiKeyNote {
                Text(apiKeyNote).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("API Key")
        } footer: {
            Text("Stored in the local config file (owner-only permissions) — never in UserDefaults.")
        }
    }

    private var voiceInputSection: some View {
        Section {
            Picker("Input mode", selection: $store.inputMode) {
                ForEach(VoiceInputMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        } header: {
            Text("Voice Input")
        } footer: {
            Text("Push-to-Talk captures audio only while you hold Space (or ⌥Space), so laptop speakers and ambient alerts never interrupt the agent. Hands-Free keeps the microphone open with automatic voice detection. Applies from the next Voice segment.")
        }
    }

    private var softGateSection: some View {
        Section("Soft Gate") {
            Picker("Mode", selection: $store.softGateMode) {
                ForEach(SoftGateMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        }
    }

    private var debugSection: some View {
        Section {
            Toggle("Debug log", isOn: $store.debugLogEnabled)
            Toggle("Save utterance audio", isOn: $store.saveUtteranceAudio)
            Button("Reveal Logs in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([DebugLog.resolvedRoot()])
            }
        } header: {
            Text("Debug")
        } footer: {
            Text("Voice sessions write a voice.jsonl sidecar and a debug.jsonl event log under ~/Library/Application Support/PrimeCall/sessions (set PRIME_CALL_LOG_DIR to move the log root; folders older than 14 days are deleted at launch). No API keys, auth headers, or audio bytes are ever logged. Save utterance audio keeps each spoken utterance as a WAV next to the logs. Both toggles apply from the next Voice segment.")
        }
    }

    private var audioCheckSection: some View {
        Section {
            Button("Run Audio Check") {
                Task { await store.runAudioCheck() }
            }
            .disabled(store.audioCheck == .running)
            switch store.audioCheck {
            case .notRun:
                Text("Not run yet.").font(.caption).foregroundStyle(.secondary)
            case .running:
                Text("Running…").font(.caption).foregroundStyle(.secondary)
            case .passed(let summary):
                Label(summary, systemImage: "checkmark.circle").font(.caption)
            case .failed(let reason):
                Label(reason, systemImage: "xmark.circle").font(.caption)
            }
        } header: {
            Text("Audio Check")
        } footer: {
            Text("Verifies the audio pipeline is reachable before a voice call.")
        }
    }
}
