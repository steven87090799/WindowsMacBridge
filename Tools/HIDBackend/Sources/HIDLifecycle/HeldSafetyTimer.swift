import Foundation

/// Confined to the capture RunLoop. Owns one timer, cancelled at neutral or stop.
public final class HeldSafetyTimer {
    // DeviceCapture and its handler belong to the capture run loop. Deliver
    // there through a weak target instead of sharing the handler across
    // executors or retaining the capture owner for the lifetime of a timer.
    private final class Target: NSObject {
        weak var owner: HeldSafetyTimer?
        init(owner: HeldSafetyTimer) { self.owner = owner }
        @objc func fire(_ timer: Timer) { owner?.fire(timer) }
    }
    private(set) var timer: Timer?
    private var handler: (() -> Void)?
    public private(set) var deadline: Double?
    public init() {}
    public func cancel() {
        timer?.invalidate()
        timer = nil; deadline = nil; handler = nil
    }
    private func fire(_ sender: Timer) {
        guard timer === sender else { return }
        let action = handler
        // The callback can immediately rearm a different deadline.
        cancel()
        action?()
    }
    public func schedule(after delay: Double?, now: Double = ProcessInfo.processInfo.systemUptime,
                         handler: @escaping () -> Void) {
        guard let delay else { cancel(); return }
        let proposed = now + delay
        // Reuse an earlier timer, but never let a held-only deadline delay a
        // newly outstanding report. Further key edges cannot postpone a check.
        if let timer, timer.isValid, let deadline, deadline <= proposed { return }
        cancel()
        let next = Timer(fireAt: Date(timeIntervalSinceNow: delay), interval: 0,
                         target: Target(owner: self), selector: #selector(Target.fire(_:)),
                         userInfo: nil, repeats: false)
        deadline = proposed; self.handler = handler; timer = next
        // IOHID callbacks are registered in common modes too.
        RunLoop.current.add(next, forMode: .common)
    }
    deinit { timer?.invalidate() }
}
