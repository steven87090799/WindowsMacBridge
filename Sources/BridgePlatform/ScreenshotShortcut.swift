import Foundation
import CoreGraphics
import BridgeCore

/// Only the physical S key with exactly the configured Win modifier and Shift is claimed. The
/// corresponding key-up is consumed even if the modifiers were released first.
public struct ScreenshotShortcut: Sendable {
    public static let keyCode: UInt16 = 1
    private var pressed: UInt8 = 0
    public var captureKind: ScreenshotKind = .region
    public var printScreenBehavior: PrintScreenBehavior = .snipping
    public var windowsKeyModifier: WindowsKeyModifier
    public init(windowsKeyModifier: WindowsKeyModifier = .option) {
        self.windowsKeyModifier = windowsKeyModifier
    }

    public mutating func reset() { pressed = 0 }
    public static func supports(_ key: UInt16) -> Bool { key == keyCode || key == 105 }

    /// Validate annotated local delivery before claiming a new screenshot press.
    /// Releases remain paired even after the menu closes or modifiers change.
    mutating func handle(type: CGEventType, event: CGEvent, foreground: Int32,
                         allowsCapture: Bool) -> ScreenshotDecision {
        var allowed = allowsCapture
        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let kind = WindowsScreenshotShortcuts.match(
                key: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                modifiers: InputEngine.modifiers(event.flags),
                windowsKey: windowsKeyModifier, printScreen: printScreenBehavior)
            allowed = allowed && kind.map { DestinationSemanticPolicy.acceptsScreenshotDelivery(
                target: Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID)),
                foreground: foreground, kind: $0) } == true
        }
        return handle(type: type, event: event, allowsCapture: allowed)
    }

    /// The same native event adapter used by the screenshot tap and regression tests.
    public mutating func handle(type: CGEventType, event: CGEvent, allowsCapture: Bool = true) -> ScreenshotDecision {
        // Check provenance before touching the held-key ledger, including key-up.
        // Event taps may be recreated in either order after permission/session recovery.
        guard !EventRewriter.isGeneratedByBridge(event) else { return .passThrough }
        guard type == .keyDown || type == .keyUp else { return .passThrough }
        let flags = event.flags
        return handle(keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                      isDown: type == .keyDown,
                      isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                      command: flags.contains(.maskCommand), shift: flags.contains(.maskShift),
                      option: flags.contains(.maskAlternate), control: flags.contains(.maskControl),
                      allowsCapture: allowsCapture)
    }

    public mutating func handle(keyCode: UInt16, isDown: Bool, isRepeat: Bool,
                                command: Bool, shift: Bool, option: Bool, control: Bool,
                                allowsCapture: Bool = true) -> ScreenshotDecision {
        guard Self.supports(keyCode) else { return .passThrough }
        let bit: UInt8 = keyCode == Self.keyCode ? 1 : 2
        if !isDown {
            guard pressed & bit != 0 else { return .passThrough }
            pressed &= ~bit
            return .suppress
        }
        if isRepeat { return pressed & bit != 0 ? .suppress : .passThrough }
        // A non-repeat down after a lost key-up starts a fresh chord.
        pressed &= ~bit
        var flags: Modifiers = []
        if command { flags.insert(.command) }; if option { flags.insert(.option) }
        if shift { flags.insert(.shift) }; if control { flags.insert(.control) }
        guard allowsCapture, let kind = WindowsScreenshotShortcuts.match(key: keyCode, modifiers: flags,
            windowsKey: windowsKeyModifier, printScreen: printScreenBehavior) else { return .passThrough }
        captureKind = kind
        pressed |= bit
        return .capture
    }
}

public enum ScreenshotDecision: Equatable, Sendable {
    case passThrough, suppress, capture
}

/// Pairs native screenshot keys across local and Universal Control input streams.
struct NativeScreenshotPresses {
    // A Universal Control sender can disappear without an up. Keep its bounded
    // ownership and redelivery history independent of the local keyboard.
    private var local = ScreenshotPressGroup()
    private var universalControl = ScreenshotPressGroup()
    var isEmpty: Bool { local.isEmpty && universalControl.isEmpty }

    mutating func releaseNeutralKeys(_ down: Set<UInt16>) { local.releaseNeutralKeys(down) }
    mutating func discardRevokedSources() { universalControl.discardRevokedSources() }

    mutating func handle(key: UInt16, evidence: InputOriginEvidence, source: SourceWorkToken?,
                         isDown: Bool, isRepeat: Bool, allowsCapture: Bool, timestamp: UInt64 = 0) -> ScreenshotDecision {
        if let source {
            return universalControl.handle(key: key, evidence: evidence, source: source, isDown: isDown,
                                           isRepeat: isRepeat, allowsCapture: allowsCapture, timestamp: timestamp)
        }
        return local.handle(key: key, evidence: evidence, source: nil, isDown: isDown,
                            isRepeat: isRepeat, allowsCapture: allowsCapture, timestamp: timestamp)
    }
}

private struct ScreenshotPressGroup {
    private struct Press {
        let key: UInt16
        let processID: Int32
        let stateID: Int64
        let source: SourceWorkToken?
        let timestamp: UInt64
    }
    private var slots = [Press?](repeating: nil, count: 4)
    // Separate from held ownership. A duplicate may arrive after the up or
    // after neutral recovery. Only keep the four most recent claimed downs.
    private var recent = [Press?](repeating: nil, count: 4)
    private var nextRecent = 0
    var isEmpty: Bool { slots.allSatisfy { $0 == nil } }

    // Called once after disabling. A remote key has no comparable local HID state.
    mutating func releaseNeutralKeys(_ down: Set<UInt16>) {
        for i in slots.indices {
            guard let press = slots[i], press.source == nil, !down.contains(press.key) else { continue }
            slots[i] = nil
        }
    }

    mutating func discardRevokedSources() {
        for i in slots.indices where slots[i]?.source?.isCurrent == false { slots[i] = nil }
        for i in recent.indices where recent[i]?.source?.isCurrent == false { recent[i] = nil }
    }

    mutating func handle(key: UInt16, evidence: InputOriginEvidence, source: SourceWorkToken?,
                         isDown: Bool, isRepeat: Bool, allowsCapture: Bool, timestamp: UInt64 = 0) -> ScreenshotDecision {
        func sameStream(_ slot: Press?) -> Bool {
            guard let slot else { return false }
            return slot.key == key && slot.processID == evidence.processID &&
                slot.stateID == evidence.stateID && slot.source == source
        }
        let existing = slots.firstIndex(where: sameStream)
        // Re-delivery is not a new capture. A late up must not retire a newer
        // down on the same stream. Untimed events retain the lost-up fallback.
        if let existing, let old = slots[existing], timestamp != 0, old.timestamp != 0,
           timestamp < old.timestamp || (isDown && timestamp == old.timestamp) { return .suppress }
        if isDown, !isRepeat, allowsCapture, timestamp != 0,
           recent.contains(where: { $0?.timestamp == timestamp && sameStream($0) }) { return .suppress }
        if !isDown || isRepeat {
            guard let existing, source?.isCurrent != false else { return .passThrough }
            if !isDown { slots[existing] = nil }
            return .suppress
        }
        // A new non-repeat down supersedes a release lost during a disconnect.
        if let existing { slots[existing] = nil }
        guard allowsCapture, source?.isCurrent != false,
              let slot = slots.firstIndex(where: { $0 == nil }) else { return .passThrough }
        let claimed = Press(key: key, processID: evidence.processID, stateID: evidence.stateID,
                            source: source, timestamp: timestamp)
        slots[slot] = claimed
        if timestamp != 0 {
            recent[nextRecent] = claimed
            nextRecent = (nextRecent + 1) % recent.count
        }
        return .capture
    }
}

@available(*, deprecated, message: "The current screenshot service does not schedule periodic checks.")
public enum ScreenshotCheckSchedule {
    public static let interval: TimeInterval = 30 * 24 * 60 * 60
    public static func delay(lastCheck: Date?, now: Date) -> TimeInterval {
        guard let lastCheck else { return interval }
        return min(interval, max(1, lastCheck.addingTimeInterval(interval).timeIntervalSince(now)))
    }
}
