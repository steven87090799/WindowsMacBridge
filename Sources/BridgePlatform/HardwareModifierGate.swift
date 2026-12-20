import CoreGraphics

/// Only these momentary modifiers can straddle a Fn/Control remap. HID state
/// covers more than the built-in keyboard and can retain unrelated buttons
/// across lock/unlock. Never probe Caps Lock, power (127), or ordinary keys here.
enum HardwareModifierGate {
    // Left/right Control, Command, Option, Shift, and Fn/Globe.
    static let keys: [CGKeyCode] = [59, 62, 55, 54, 58, 61, 56, 60, 63]

    static func isNeutral(flags: CGEventFlags, keyDown: (CGKeyCode) -> Bool) -> Bool {
        InputEngine.modifiers(flags).isEmpty && !keys.contains(where: keyDown)
    }

    /// Called from maintenance or immediately before a native property write.
    static func isNeutral() -> Bool {
        isNeutral(flags: CGEventSource.flagsState(.hidSystemState)) {
            CGEventSource.keyState(.hidSystemState, key: $0)
        }
    }
}

/// A missed flagsChanged must not leave the engine waiting for another key.
/// A continuous wait gets a fixed budget, independent of incoming key traffic.
/// After that, only a new input/lifecycle signal or manual recheck can retry.
struct ModifierReleaseRetry {
    private static let offsets = [0.15, 0.5, 1.5, 3.0]
    private var start: Double?
    private(set) var deadline: Double?
    var timedOut: Bool { start != nil && deadline == nil }

    mutating func update(waiting: Bool, now: Double) {
        guard waiting else { self = Self(); return }
        let origin = start ?? now
        start = origin
        deadline = Self.offsets.first(where: { origin + $0 > now }).map { origin + $0 }
    }
}
