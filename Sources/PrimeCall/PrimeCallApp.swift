import SwiftUI

@main
struct PrimeCallApp: App {
    @State private var model = TextModeViewModel.live()

    var body: some Scene {
        WindowGroup {
            SingleSessionView(model: model)
                .frame(minWidth: 620, minHeight: 460)
        }
    }
}
