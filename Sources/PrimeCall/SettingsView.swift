import SwiftUI

/// Settings sheet (issue #17 Part 1): provider picker, generic base URL and model,
/// API key (stored only in the Keychain), soft-gate mode, and the Audio Check
/// status button.
@MainActor
public struct SettingsView: View {
    @Bindable private var store: SettingsStore

    @State private var apiKeyDraft: String
    @State private var apiKeyNote: String?

    public init(store: SettingsStore) {
        self.store = store
        _apiKeyDraft = State(initialValue: store.apiKey() ?? "")
    }

    public var body: some View {
        Form {
            providerSection
            endpointSection
            apiKeySection
            softGateSection
            audioCheckSection
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 420)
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
        Section("Endpoint") {
            TextField("Base URL (for example https://api.example.com/v1)", text: $store.baseURLText)
            if case .invalid(let reason) = store.validatedBaseURL, !store.baseURLText.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            TextField("Model", text: $store.model)
        }
    }

    private var apiKeySection: some View {
        Section {
            SecureField("API key", text: $apiKeyDraft)
            HStack {
                Button("Save to Keychain") {
                    do {
                        try store.setAPIKey(apiKeyDraft)
                        apiKeyNote = apiKeyDraft.isEmpty ? "Key removed." : "Key saved to Keychain."
                    } catch {
                        apiKeyNote = "Keychain error: \(error.localizedDescription)"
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
            Text("Stored only in the macOS Keychain — never in UserDefaults or plain files.")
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
