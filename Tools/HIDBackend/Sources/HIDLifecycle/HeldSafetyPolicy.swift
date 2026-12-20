/// One-shot loss guard for captured input. Neutral idle has no deadline at all.
/// While anything could be left pressed on the virtual devices (held keys,
/// modifiers, pointing buttons) or reports have not been completed by the
/// driver (including a final key-up or button-up), a single deadline makes the
/// capture re-check driver progress; a stalled driver then fails closed.
public enum HeldSafetyPolicy {
    /// Re-check soon after the VirtualHID stall threshold (500 ms) can trip.
    public static let outstandingDeadline = 0.6
    public static let heldDeadline = 1.0
    public static func deadline(capturing: Bool, heldOutput: Bool, pointingButtons: UInt32,
                                outstandingReports: UInt32) -> Double? {
        guard capturing else { return nil }
        if outstandingReports > 0 { return outstandingDeadline }
        if heldOutput || pointingButtons != 0 { return heldDeadline }
        return nil
    }
}

/// An elapsed interval alone never authorizes a release. Only two consecutive
/// independent safety ticks with a newer neutral HID value contradict a down.
public struct HeldReleaseEvidence: Sendable {
    private let down: UInt64
    private var candidate: UInt64?
    public init(down: UInt64) { self.down = down }
    public mutating func confirmsRelease(neutralTimestamp: UInt64) -> Bool {
        guard down > 0, neutralTimestamp > down else { candidate = nil; return false }
        defer { candidate = neutralTimestamp }
        return candidate.map { neutralTimestamp >= $0 } ?? false
    }
}
