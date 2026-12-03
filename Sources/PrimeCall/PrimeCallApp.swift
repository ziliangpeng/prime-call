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
    }
}
