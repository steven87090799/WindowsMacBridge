/// Per device. No background polling after the last failed attempt.
public struct CaptureRetry {
    private var failures = 0
    public init() {}
    public var exhausted: Bool { failures > 3 }
    public mutating func nextDelay() -> Double? {
        guard !exhausted else { return nil }
        failures += 1
        switch failures {
        case 1: return 0.1
        case 2: return 0.5
        case 3: return 2
        default: return nil
        }
    }
}
