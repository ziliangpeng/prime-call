import AppKit
import SwiftUI

import CallCore

/// Settings sheet (issue #17 Part 1), laid out as quiet grouped rows: provider picker, generic base URL, model,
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
    @Environment(\.dismiss) private var dismiss

    public init(store: SettingsStore, showsConfigurationBanner: Bool = false) {
        self.store = store
        self.showsConfigurationBanner = showsConfigurationBanner
        _apiKeyDraft = State(initialValue: store.apiKey() ?? "")
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings")
                    .font(QI.display(17))
                    .tracking(-0.3)
                    .foregroundStyle(QI.ink)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(QILinkButtonStyle(tint: QI.ink))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
            QIHairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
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
                .padding(.horizontal, 26)
                .padding(.vertical, 20)
            }
        }
        .frame(minWidth: 520, minHeight: 460)
        .background(QI.window)
        .tint(QI.ink)
    }

    private var configurationBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.badge.exclamationmark")
                .foregroundStyle(QI.warn)
            Text("Configure your Voice provider URL and model to start Voice Mode.")
                .font(QI.text(13))
                .foregroundStyle(QI.ink)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(QI.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
    }

    private var providerSection: some View {
        group("Provider") {
            row("Provider") {
                Picker("Provider", selection: $store.provider) {
                    ForEach(SettingsProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
        }
    }

    private var endpointSection: some View {
        group(
            "Endpoint",
            footer: "The base URL may be an API base (…/v1) or a full /chat/completions URL; chat, transcription, and speech endpoints are derived from it. Settings persist to the config file at \(store.configFilePath)."
        ) {
            field("Base URL", prompt: "https://api.example.com/v1", text: $store.baseURLText)
            if case .invalid(let reason) = store.validatedBaseURL, !store.baseURLText.isEmpty {
                note(reason)
            }
            field("Model", prompt: "Chat / Realtime", text: $store.model)
            if store.provider == .f2HTTP {
                field("STT model", prompt: "optional override", text: $store.sttModel)
                field("TTS model", prompt: "optional override", text: $store.ttsModel)
            }
            field("TTS voice", prompt: "F1 / F2", text: $store.voiceName)
        }
    }

    private var apiKeySection: some View {
        group(
            "API Key",
            footer: "Stored in the local config file (owner-only permissions) — never in UserDefaults."
        ) {
            row("API key") {
                SecureField("", text: $apiKeyDraft)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .font(QI.mono(12))
            }
            row("") {
                HStack(spacing: 14) {
                    Button("Remove") {
                        do {
                            try store.clearAPIKey()
                            apiKeyDraft = ""
                            apiKeyNote = "Key removed."
                        } catch {
                            apiKeyNote = "Keychain error: \(error.localizedDescription)"
                        }
                    }
                    .buttonStyle(QILinkButtonStyle(tint: QI.danger))
                    .disabled(store.apiKey() == nil)
                    Button("Save API Key") {
                        do {
                            try store.setAPIKey(apiKeyDraft)
                            apiKeyNote = apiKeyDraft.isEmpty ? "Key removed." : "Key saved to config file."
                        } catch {
                            apiKeyNote = "Save error: \(error.localizedDescription)"
                        }
                    }
                    .buttonStyle(QILinkButtonStyle(tint: QI.ink))
                    .disabled(apiKeyDraft == (store.apiKey() ?? ""))
                }
            }
            if let apiKeyNote {
                note(apiKeyNote)
            }
        }
    }

    private var voiceInputSection: some View {
        group(
            "Voice Input",
            footer: "Push-to-Talk captures audio only while you hold Space (or ⌥Space), so laptop speakers and ambient alerts never interrupt the agent. Hands-Free keeps the microphone open with automatic voice detection. Applies from the next Voice segment."
        ) {
            row("Input mode") {
                Picker("Input mode", selection: $store.inputMode) {
                    ForEach(VoiceInputMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
    }

    private var softGateSection: some View {
        group("Soft Gate") {
            row("Mode") {
                Picker("Mode", selection: $store.softGateMode) {
                    ForEach(SoftGateMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
        }
    }

    private var debugSection: some View {
        group(
            "Debug",
            footer: "Voice sessions write a voice.jsonl sidecar and a debug.jsonl event log under ~/Library/Application Support/PrimeCall/sessions (set PRIME_CALL_LOG_DIR to move the log root; folders older than 14 days are deleted at launch). No API keys, auth headers, or audio bytes are ever logged. Save utterance audio keeps each spoken utterance as a WAV next to the logs. Both toggles apply from the next Voice segment."
        ) {
            row("Debug log") {
                Toggle("Debug log", isOn: $store.debugLogEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            row("Save utterance audio") {
                Toggle("Save utterance audio", isOn: $store.saveUtteranceAudio)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            row("") {
                Button("Reveal Logs in Finder") {
                    NSWorkspace.shared.open(DebugLog.resolvedRoot())
                }
                .buttonStyle(QILinkButtonStyle(tint: QI.ink))
            }
        }
    }

    private var audioCheckSection: some View {
        group(
            "Audio Check",
            footer: "Verifies the audio pipeline is reachable before a voice call."
        ) {
            row(audioCheckStatusText) {
                Button("Run Audio Check") {
                    Task { await store.runAudioCheck() }
                }
                .buttonStyle(QILinkButtonStyle(tint: QI.ink))
                .disabled(store.audioCheck == .running)
            }
        }
    }

    private var audioCheckStatusText: String {
        switch store.audioCheck {
        case .notRun: return "Not run yet"
        case .running: return "Running…"
        case .passed(let summary): return summary
        case .failed(let reason): return reason
        }
    }

    // MARK: Building blocks

    private func group<Content: View>(
        _ title: String,
        footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(QI.text(11, weight: .semibold))
                .foregroundStyle(QI.ink3)
                .padding(.leading, 2)
            VStack(spacing: 0) {
                _VariadicRows { content() }
            }
            .background(QI.fill, in: RoundedRectangle(cornerRadius: 9))
            if let footer {
                Text(footer)
                    .font(QI.text(11))
                    .foregroundStyle(QI.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }

    private func row<Trailing: View>(_ label: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(QI.text(13))
                .foregroundStyle(QI.ink)
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
    }

    private func field(_ label: String, prompt: String, text: Binding<String>) -> some View {
        row(label) {
            TextField("", text: text, prompt: Text(prompt).foregroundStyle(QI.ink4))
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .font(QI.mono(12))
                .frame(maxWidth: 300)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(QI.text(11))
            .foregroundStyle(QI.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
    }
}

/// Lays out the rows of a settings group with hairline separators between them.
private struct _VariadicRows<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Group(subviews: content) { subviews in
            ForEach(Array(subviews.enumerated()), id: \.offset) { index, subview in
                if index > 0 { QIHairline() }
                subview
            }
        }
    }
}
