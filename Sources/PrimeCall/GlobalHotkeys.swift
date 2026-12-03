import Carbon.HIToolbox
import Observation

// MARK: - Actions and bindings

/// The global hotkey actions (issue #17 part 2): Push-to-Talk, Toggle Mute, and
/// Start/End Voice Mode. Registration is opt-in — nothing is hotkey-enabled until
/// the app explicitly calls `GlobalHotkeys.enable`.
public enum HotkeyAction: String, CaseIterable, Sendable, Identifiable {
    /// Hold to talk: unmuted while the key is down, muted again on release.
    case pushToTalk
    case toggleMute
    case toggleVoiceMode

    public var id: String { rawValue }

    /// Stable Carbon hot-key id (never reuses zero, which Carbon reserves).
    public var carbonID: UInt32 {
        switch self {
        case .pushToTalk: 1
        case .toggleMute: 2
        case .toggleVoiceMode: 3
        }
    }

    public var displayName: String {
        switch self {
        case .pushToTalk: "Push-to-Talk"
        case .toggleMute: "Toggle Mute"
        case .toggleVoiceMode: "Start / End Voice Mode"
        }
    }

    /// The default binding: ⌥Space (talk), ⌃⌥M (mute), ⌥⇧V (voice mode).
    /// Key codes are Mac virtual keys (Space 0x31, M 0x2E, V 0x09); modifiers are
    /// Carbon masks.
    public var defaultBinding: HotkeyBinding {
        switch self {
        case .pushToTalk:
            HotkeyBinding(keyCode: 0x31, modifiers: UInt32(optionKey))
        case .toggleMute:
            HotkeyBinding(keyCode: 0x2E, modifiers: UInt32(controlKey | optionKey))
        case .toggleVoiceMode:
            HotkeyBinding(keyCode: 0x09, modifiers: UInt32(optionKey | shiftKey))
        }
    }
}

/// One Carbon binding: a virtual key code plus Carbon modifier masks.
public struct HotkeyBinding: Equatable, Sendable {
    public let keyCode: UInt32
    public let modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

// MARK: - Registrar seam

/// The registration seam, injectable so unit tests run headless (no real Carbon
/// hotkeys, no accessibility permissions).
public protocol HotkeyRegistrar: Sendable {
    /// Registers `id` with the given binding. `onPress` fires on key-down and
    /// `onRelease` (when given) on key-up. Returns false when registration was
    /// rejected (for example the combo is already taken system-wide).
    @discardableResult
    func register(
        id: UInt32,
        binding: HotkeyBinding,
        onPress: @escaping @Sendable () -> Void,
        onRelease: (@Sendable () -> Void)?
    ) -> Bool

    /// Unregisters `id`. Returns false when it was not registered.
    @discardableResult
    func unregister(id: UInt32) -> Bool
}

// MARK: - Carbon registrar

/// The real registrar: `RegisterEventHotKey` / `UnregisterEventHotKey` on the
/// application event target, with one shared handler for pressed and released.
///
/// Handlers run on the main thread (Carbon app events are delivered there), but
/// they are stored `@Sendable` so the seam stays concurrency-clean.
public final class CarbonHotkeyRegistrar: HotkeyRegistrar, @unchecked Sendable {
    public static let shared = CarbonHotkeyRegistrar()

    /// The hot-key signature: 'PRMC' (Prime Call).
    private static let signature: OSType = 0x5052_4D43
    private static let installLock = NSLock()
    private nonisolated(unsafe) static var installed = false

    private let lock = NSLock()
    private var handlers: [UInt32: (press: @Sendable () -> Void, release: @Sendable () -> Void)] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]

    private let handler: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return noErr }
        let registrar = Unmanaged<CarbonHotkeyRegistrar>
            .fromOpaque(userData)
            .takeUnretainedValue()
        registrar.dispatch(event)
        return noErr
    }

    public init() {}

    @discardableResult
    public func register(
        id: UInt32,
        binding: HotkeyBinding,
        onPress: @escaping @Sendable () -> Void,
        onRelease: (@Sendable () -> Void)?
    ) -> Bool {
        installHandlerIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        guard refs[id] == nil else {
            // Already registered: refresh the handlers, keep the Carbon ref.
            handlers[id] = (onPress, onRelease ?? {})
            return true
        }
        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else { return false }
        refs[id] = hotKeyRef
        handlers[id] = (onPress, onRelease ?? {})
        return true
    }

    @discardableResult
    public func unregister(id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let ref = refs.removeValue(forKey: id) else { return false }
        handlers[id] = nil
        UnregisterEventHotKey(ref)
        return true
    }

    // MARK: Event dispatch (main thread, from Carbon)

    private func dispatch(_ event: EventRef) {
        var hotKeyID = EventHotKeyID()
        var actualSize = 0
        guard GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            &actualSize,
            &hotKeyID
        ) == noErr else { return }
        lock.lock()
        let handler = handlers[hotKeyID.id]
        lock.unlock()
        switch GetEventKind(event) {
        case UInt32(kEventHotKeyPressed): handler?.press()
        case UInt32(kEventHotKeyReleased): handler?.release()
        default: break
        }
    }

    /// Installs the shared pressed/released handler once, on the application target.
    private func installHandlerIfNeeded() {
        Self.installLock.lock()
        defer { Self.installLock.unlock() }
        if Self.installed == false {
            var specs = [
                EventTypeSpec(
                    eventClass: FourCharCode(kEventClassKeyboard),
                    eventKind: UInt32(kEventHotKeyPressed)
                ),
                EventTypeSpec(
                    eventClass: FourCharCode(kEventClassKeyboard),
                    eventKind: UInt32(kEventHotKeyReleased)
                ),
            ]
            let userData = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                handler,
                specs.count,
                &specs,
                userData,
                nil
            )
            Self.installed = status == noErr
        }
    }
}

// MARK: - Manager

/// Opt-in global hotkeys (issue #17 part 2). The app registers actions explicitly
/// with `enable`; `disable` / `disableAll` unregister, and every registration is
/// cleaned up in `deinit`.
@MainActor @Observable
public final class GlobalHotkeys {
    /// Registration was rejected by the registrar (for example a system-wide
    /// conflict); the action stays unregistered.
    public struct RegistrationError: Error, Equatable {
        public let action: HotkeyAction
    }

    public private(set) var activeActions: Set<HotkeyAction> = []

    private let registrar: any HotkeyRegistrar
    private let bindings: [HotkeyAction: HotkeyBinding]
    @ObservationIgnored private var pressHandlers: [HotkeyAction: @MainActor @Sendable () -> Void] = [:]
    @ObservationIgnored private var releaseHandlers: [HotkeyAction: @MainActor @Sendable () -> Void] = [:]
    /// Plain ids so `deinit` (nonisolated) can unregister without touching
    /// observable state.
    @ObservationIgnored private var registeredIDs: Set<UInt32> = []

    public init(
        registrar: any HotkeyRegistrar = CarbonHotkeyRegistrar.shared,
        bindings: [HotkeyAction: HotkeyBinding] = [:]
    ) {
        self.registrar = registrar
        var map: [HotkeyAction: HotkeyBinding] = [:]
        for action in HotkeyAction.allCases {
            map[action] = action.defaultBinding
        }
        for (action, binding) in bindings {
            map[action] = binding
        }
        self.bindings = map
    }

    public func isEnabled(_ action: HotkeyAction) -> Bool {
        activeActions.contains(action)
    }

    /// Opts one action in: registers it with the registrar and arms its handlers.
    /// `onRelease` is meaningful only for Push-to-Talk (key-up).
    public func enable(
        _ action: HotkeyAction,
        onPress: (@MainActor @Sendable () -> Void)? = nil,
        onRelease: (@MainActor @Sendable () -> Void)? = nil
    ) throws {
        if let onPress { pressHandlers[action] = onPress }
        if let onRelease { releaseHandlers[action] = onRelease }
        let id = action.carbonID
        // Carbon delivers on the main thread, but the seam only promises
        // sync-@Sendable callbacks: dispatch synchronously when already on main,
        // hop through a task otherwise.
        let registered = registrar.register(
            id: id,
            binding: bindings[action] ?? action.defaultBinding,
            onPress: { [weak self] in
                Self.dispatchOnMain { self?.dispatchPress(action) }
            },
            onRelease: { [weak self] in
                Self.dispatchOnMain { self?.dispatchRelease(action) }
            }
        )
        guard registered else {
            activeActions.remove(action)
            registeredIDs.remove(id)
            throw RegistrationError(action: action)
        }
        registeredIDs.insert(id)
        activeActions.insert(action)
    }

    /// Unregisters one action. Unregistering never throws: a hotkey that failed to
    /// register (or was already unregistered) is simply not active.
    public func disable(_ action: HotkeyAction) {
        let id = action.carbonID
        registrar.unregister(id: id)
        registeredIDs.remove(id)
        activeActions.remove(action)
    }

    /// Unregisters everything this manager registered.
    public func disableAll() {
        for action in activeActions {
            disable(action)
        }
    }

    deinit {
        // Plain registrar calls: no main-actor state is touched here.
        for id in registeredIDs {
            registrar.unregister(id: id)
        }
    }

    // MARK: Dispatch (registrar callbacks hop to the main actor)

    private func dispatchPress(_ action: HotkeyAction) {
        pressHandlers[action]?()
    }

    private func dispatchRelease(_ action: HotkeyAction) {
        releaseHandlers[action]?()
    }

    private nonisolated static func dispatchOnMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            Task { @MainActor in body() }
        }
    }
}
