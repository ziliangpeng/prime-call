import AppKit

// MARK: - Local Spacebar hold-to-talk monitor

/// Local hold-to-talk monitor for the push-to-talk input mode: while Voice
/// Mode is active in push-to-talk mode, holding Space (plain, no
/// Cmd/Ctrl/Option modifiers, no text editing focused) opens the mic gate;
/// releasing it sends the captured utterance.
///
/// A local `NSEvent` monitor, not a global hotkey: it only sees keys
/// delivered to this app, so other apps are unaffected, and typing in the
/// composer, Settings, or any text field is passed through untouched. The
/// global ⌥Space hotkey covers the app-not-focused case.
@MainActor
public final class SpacebarPushToTalkMonitor {
    /// Space's Mac virtual key code (kVK_Space).
    static let spaceKeyCode: UInt16 = 49

    private let onPress: () -> Void
    private let onRelease: () -> Void
    /// The monitor token. `nonisolated(unsafe)` so the nonisolated deinit can
    /// remove it (the class lives and dies on the main thread — local monitors
    /// are main-thread-only anyway).
    nonisolated(unsafe) private var monitor: Any?
    private var pressActive = false

    public init(onPress: @escaping () -> Void, onRelease: @escaping () -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
    }

    /// Installs the local monitor. Idempotent.
    public func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    /// Removes the monitor and releases a still-held press (so a Voice Mode
    /// exit mid-hold never leaves the capture gate open).
    public func stop() {
        if let installed = monitor {
            NSEvent.removeMonitor(installed)
            monitor = nil
        }
        if pressActive {
            pressActive = false
            onRelease()
        }
    }

    deinit {
        // Local monitors are main-thread-only; the owner normally calls
        // `stop()`, this is the safety net for a forgotten teardown.
        if Thread.isMainThread, let monitor {
            MainActor.assumeIsolated {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    /// Whether a hold began and has not been released yet.
    var isPressActive: Bool { pressActive }
    /// Whether the monitor is installed.
    var isRunning: Bool { monitor != nil }

    /// The local-monitor handler: returns `nil` to swallow the event (the
    /// Space beep and key repeats), or the event unchanged to pass it through.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard Self.isHoldToTalkKey(event) else { return event }
        // A focused text editor (the composer, Settings fields, search) keeps
        // the keystroke: typing spaces must never trigger capture.
        if Self.textEditingHasFocus {
            return event
        }
        switch event.type {
        case .keyDown:
            if !event.isARepeat, !pressActive {
                pressActive = true
                onPress()
            }
            return nil
        case .keyUp:
            if pressActive {
                pressActive = false
                onRelease()
            }
            return nil
        default:
            return event
        }
    }

    /// Key classification: plain Space, no Cmd/Ctrl/Option modifiers (Shift is
    /// allowed — it does not change Space's meaning).
    static func isHoldToTalkKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == spaceKeyCode else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return flags.intersection([.command, .control, .option]).isEmpty
    }

    /// True when a text view currently owns the key window's first responder
    /// (SwiftUI text fields install an `NSTextView` field editor). `nil` when
    /// no app instance / key window exists (headless tests, teardown) — then
    /// no text editing is in focus.
    static var textEditingHasFocus: Bool {
        guard let app = NSApp else { return false }
        return app.keyWindow?.firstResponder is NSTextView
    }
}
