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

public enum ScreenshotCheckSchedule {
    public static let interval: TimeInterval = 30 * 24 * 60 * 60
    public static func delay(lastCheck: Date?, now: Date) -> TimeInterval {
        guard let lastCheck else { return interval }
        return min(interval, max(1, lastCheck.addingTimeInterval(interval).timeIntervalSince(now)))
    }
}
