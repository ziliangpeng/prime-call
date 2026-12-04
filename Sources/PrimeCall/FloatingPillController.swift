import AppKit
import Observation
import SwiftUI

// MARK: - Panel controller

/// Owns the floating Voice Mode pill panel (issue #17 part 2).
///
/// The panel is non-activating: clicking its buttons never steals focus from
/// whatever app is in front, and it joins every Space (and full-screen auxiliaries)
/// so the voice controls stay reachable. It is shown ONLY while Voice Mode is
/// active — `setVisible(false)` on exit back to Text Mode — and can be dragged via
/// its background.
@MainActor @Observable
public final class FloatingPillController {
    /// Whether the pill is currently shown (mirrors the panel's ordered state; the
    /// source of truth the UI binds to Voice Mode's active flag).
    public private(set) var isShown = false

    /// The configured panel. Exposed read-only for tests and diagnostics.
    public let panel: NSPanel

    /// Creates the pill panel around `rootView`. The panel starts hidden; call
    /// `setVisible(true)` when Voice Mode activates.
    public init(rootView: some View) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 56),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        // Never steal focus from other apps: non-activating, key only when needed,
        // and it does NOT hide when the app deactivates (the whole point).
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.title = "Prime Call Voice"
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        // The hosting controller must NOT drive the borderless panel's size.
        // Its default sizingOptions resize the panel to the SwiftUI content
        // (620x56 collapsed to 293x40); the window resize invalidates
        // safe-area insets, SwiftUI requests another update, and AppKit
        // eventually aborts with NSGenericException ("more Update Constraints
        // in Window passes than there are views"). Keep the panel a fixed
        // 620x56 and let the pill center inside it; the transparent panel
        // background hides the extra width.
        let hostingController = NSHostingController(
            rootView: AnyView(
                rootView.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            )
        )
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        panel.setContentSize(NSSize(width: 620, height: 56))
        self.panel = panel
        position()
    }

    deinit {
        // The controller is released on the main thread (it is @MainActor and only
        // the window holds it); a deallocating window disappears on its own.
    }

    /// Shows or hides the pill. Bind this to Voice Mode's active state: shown only
    /// while Voice Mode is live, hidden on exit back to Text Mode.
    public func setVisible(_ visible: Bool) {
        guard visible != isShown else { return }
        if visible {
            position()
            panel.orderFrontRegardless()
            isShown = true
        } else {
            panel.orderOut(nil)
            isShown = false
        }
    }

    // MARK: Placement

    /// Top-center of the main screen, below any notch/menu extras.
    private func position() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(
            NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.maxY - size.height - 12
            )
        )
    }
}
