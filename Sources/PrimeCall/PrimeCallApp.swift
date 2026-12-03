import SwiftUI

@main
struct PrimeCallApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

/// Empty scaffold window; real session UI lands with M1 (requirements A1).
struct ContentView: View {
    var body: some View {
        Text("Prime Call")
            .font(.title)
            .padding()
    }
}
