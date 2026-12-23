// Adapted from vchewing-input-helper @ 43779320 (MIT). See Resources/Licenses/VChewingGuard.txt.
import Carbon
import Foundation

/// Carbon's application target and the drain both run on the main thread.
/// Keep only explicit press/release pairs, with a single scheduled drain.
struct HotkeyPressQueue {
    private var held = false
    private var scheduled = false
    private(set) var revision: UInt64 = 0
    private(set) var pending = 0
    private(set) var overflow = false
    mutating func observe(pressed: Bool) -> Bool {
        guard pressed else { held = false; return false }
        guard !held else { return false }
        held = true
        if pending == 16 { overflow = true; return false }
        pending += 1
        guard !scheduled else { return false }
        scheduled = true
        return true
    }
    mutating func takeBatch() -> (count: Int, overflow: Bool, revision: UInt64) {
        defer { pending = 0; overflow = false; scheduled = false }
        return (pending, overflow, revision)
    }
    mutating func invalidate(resetHeld: Bool = true) {
        revision &+= 1
        pending = 0; overflow = false
        if resetHeld { held = false }
    }
}

final class HotkeyManager {
    var onHotkey: (() -> Void)?
    private var eventHandler: EventHandlerRef?
    private var hotKeyReference: EventHotKeyRef?
    private var activePreset: HotkeyPreset?
    private var events = HotkeyPressQueue()
    private var registrationID: UInt32 = 0
    var onOverflow: (() -> Void)?

    var isRegistered: Bool { hotKeyReference != nil }

    init() {
        installEventHandler()
    }
    deinit { stop() }

    @discardableResult
    func register(_ preset: HotkeyPreset) -> OSStatus {
        if eventHandler == nil { installEventHandler() }
        guard eventHandler != nil else { return OSStatus(eventNotHandledErr) }
        if activePreset == preset, hotKeyReference != nil {
            return noErr
        }

        let previousPreset = activePreset
        events.invalidate()
        if let hotKeyReference {
            UnregisterEventHotKey(hotKeyReference)
            self.hotKeyReference = nil
        }

        let status = registerReference(for: preset)
        if status == noErr {
            activePreset = preset
            FileLogger.shared.log("Global hotkey registered: \(preset.title)")
            return status
        }

        FileLogger.shared.log("Global hotkey registration failed (OSStatus \(status)): \(preset.title)")
        activePreset = nil

        if let previousPreset {
            let rollbackStatus = registerReference(for: previousPreset)
            if rollbackStatus == noErr {
                activePreset = previousPreset
                FileLogger.shared.log("Restored previous global hotkey after failed replacement: \(previousPreset.title)")
            } else {
                FileLogger.shared.log(
                    "Unable to restore previous global hotkey (OSStatus \(rollbackStatus)): \(previousPreset.title)"
                )
            }
        }

        return status
    }

    func discardPending() { events.invalidate(resetHeld: false) }

    func suspend() {
        events.invalidate()
        if let hotKeyReference {
            UnregisterEventHotKey(hotKeyReference)
            self.hotKeyReference = nil
        }
        activePreset = nil
    }

    func stop() {
        suspend()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func registerReference(for preset: HotkeyPreset) -> OSStatus {
        registrationID &+= 1
        let identifier = EventHotKeyID(signature: OSType(0x56434744), id: registrationID)
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            preset.eventKeyCode,
            preset.carbonModifiers,
            identifier,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        if status == noErr {
            hotKeyReference = reference
        }
        return status
    }

    private func installEventHandler() {
        var eventTypes = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.handleCarbonEvent,
            eventTypes.count,
            &eventTypes,
            userData,
            &eventHandler
        )
        if status != noErr {
            FileLogger.shared.log("Global hotkey event handler installation failed (OSStatus \(status))")
        }
    }

    private static let handleCarbonEvent: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var identifier = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &identifier
        )
        guard status == noErr, identifier.signature == OSType(0x56434744) else {
            return OSStatus(eventNotHandledErr)
        }
        let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
        guard identifier.id == manager.registrationID, manager.isRegistered else { return OSStatus(eventNotHandledErr) }
        guard manager.events.observe(pressed: GetEventKind(event) == UInt32(kEventHotKeyPressed)) else { return noErr }
        DispatchQueue.main.async { [weak manager] in
            guard let manager else { return }
            // The callback can change policy or re-enter Carbon. New presses
            // reserve the next wake and cannot extend this batch indefinitely.
            let batch = manager.events.takeBatch()
            for _ in 0..<batch.count {
                guard manager.isRegistered, manager.events.revision == batch.revision else { return }
                manager.onHotkey?()
            }
            if batch.overflow && manager.isRegistered && manager.events.revision == batch.revision {
                manager.onOverflow?()
            }
        }
        return noErr
    }
}
