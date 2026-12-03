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
///
/// Hold-lifecycle safety: a hold can never get stuck open. A `keyUp` always
/// ends an active hold — even when a text field gained focus mid-hold — and
/// losing app focus (`didResignActive`) or the key window
/// (`NSWindow.didResignKeyNotification`) force-releases an active hold,
/// because in those cases the `keyUp` is never delivered to this monitor.
///
/// Tradeoff: while the monitor is armed, Space no longer activates a focused
/// plain `Button` (the keyDown is swallowed into a hold). Every voice control
/// is reachable by mouse; typing in text fields is unaffected.
@MainActor
public final class SpacebarPushToTalkMonitor {
    /// Space's Mac virtual key code (kVK_Space).
    static let spaceKeyCode: UInt16 = 49

    private let onPress: () -> Void
    private let onRelease: () -> Void
    /// Injected text-editing focus check (tests); defaults to the real
    /// `NSTextView` first-responder check.
    private let focusCheck: () -> Bool
    /// The monitor token. `nonisolated(unsafe)` so the nonisolated deinit can
    /// remove it (the class lives and dies on the main thread — local monitors
    /// are main-thread-only anyway).
    nonisolated(unsafe) private var monitor: Any?
    /// Lifecycle observers (app / key-window resignation). `nonisolated(unsafe)`
    /// for the same deinit reason as `monitor`.
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var pressActive = false

    public init(
        onPress: @escaping () -> Void,
        onRelease: @escaping () -> Void,
        textEditingHasFocus: (() -> Bool)? = nil
    ) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.focusCheck = textEditingHasFocus ?? { Self.textEditingHasFocus }
    }

    /// Installs the local monitor and the lifecycle observers. Idempotent.
    public func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.handle(event) ?? event
        }
        installLifecycleObservers()
    }

    /// Removes the monitor and observers, and releases a still-held press (so
    /// a Voice Mode exit mid-hold never leaves the capture gate open).
    public func stop() {
        if let installed = monitor {
            NSEvent.removeMonitor(installed)
            monitor = nil
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        releaseIfActive()
    }

    deinit {
        // Local monitors are main-thread-only; the owner normally calls
        // `stop()`, this is the safety net for a forgotten teardown.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let monitor {
                    NSEvent.removeMonitor(monitor)
                }
                for observer in observers {
                    NotificationCenter.default.removeObserver(observer)
                }
                observers = []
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
        switch event.type {
        case .keyDown:
            // A focused text editor (the composer, Settings fields, search)
            // keeps the keystroke: typing spaces must never trigger capture.
            // Only starting a hold is focus-gated — the keyUp below must not
            // be, or a hold begun outside a text field could never release.
            if focusCheck() {
                return event
            }
            if !event.isARepeat, !pressActive {
                pressActive = true
                onPress()
            }
            return nil
        case .keyUp:
            // Always end an active hold. A text field may have gained focus
            // mid-hold; dropping this keyUp would leave the capture gate open
            // and later dispatch everything buffered since the press.
            releaseIfActive()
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

    // MARK: Lifecycle observers

    /// Force-releases the hold when the app loses focus or the key window
    /// resigns: the Space `keyUp` is then delivered elsewhere (another app,
    /// another window's monitor chain) and would never arrive here — without
    /// this, the capture gate would stay open while the user is elsewhere.
    private func installLifecycleObservers() {
        let center = NotificationCenter.default
        // `queue: nil` delivers synchronously on the posting thread; AppKit
        // posts both of these on the main thread.
        let release: @Sendable (Notification) -> Void = { [weak self] _ in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                self?.releaseIfActive()
            }
        }
        observers = [
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: nil,
                using: release
            ),
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: nil,
                queue: nil,
                using: release
            ),
        ]
    }

    /// Ends the hold if one is active (idempotent).
    private func releaseIfActive() {
        guard pressActive else { return }
        pressActive = false
        onRelease()
    }
}
