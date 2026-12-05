import SwiftUI

import CallCore
import DaemonKit

@main
struct PrimeCallApp: App {
    @State private var model: TextModeViewModel
    @State private var voice: VoiceModeController
    @State private var settings: SettingsStore

    init() {
        // One daemon client shared by the Text Mode view model and the Voice Mode
        // coordinator, so both subscribe to the same event fan-out.
        let service = DaemonClient(
            clientId: "prime-call",
            configuration: DaemonClient.Configuration(socket: .discover())
        )
        // One settings store shared by the window, the Settings sheet, and the
        // Voice Mode coordinator (config file → legacy defaults → environment).
        let settings = SettingsStore()
        // Flight-recorder retention (A7): session log folders older than the
        // retention window are deleted at app start, off the main actor.
        let logRoot = DebugLog.resolvedRoot()
        Task.detached(priority: .utility) { DebugLog.pruneSessions(root: logRoot) }
        _model = State(initialValue: TextModeViewModel(service: service))
        _settings = State(initialValue: settings)
        // Rebound to the real session id as soon as the model attaches.
        _voice = State(initialValue: VoiceModeController.live(
            sessionID: SessionID("unattached"),
            service: service,
            settings: settings
        ))
    }

    var body: some Scene {
        WindowGroup {
            SingleSessionView(model: model, voice: voice, settings: settings)
                .frame(minWidth: 620, minHeight: 460)
        }
        // Single-window app (P3): remove the default File > New Window (⌘N) so the
        // key equivalent reliably belongs to the header's New Session button and
        // never opens a second window (a second daemon client on the same id).
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
