import BridgeWorkGate

/// At most one drain closure and a fixed bit mask, even during a notification storm.
/// Producers never block. Invalidation discards stale signals without adding another closure.
public final class DeferredSignalMailbox: @unchecked Sendable {
    private let storage: OpaquePointer
    public init() {
        guard let storage = WMBDeferredSignalsCreate() else { preconditionFailure("Unable to allocate signal mailbox") }
        self.storage = storage
    }
    deinit { WMBDeferredSignalsDestroy(storage) }
    public func offer(_ signal: UInt32) -> Bool {
        WMBDeferredSignalsOffer(storage, signal)
    }
    public var hasPending: Bool { WMBDeferredSignalsPending(storage) }
    public func take() -> UInt32 {
        WMBDeferredSignalsTake(storage)
    }
    /// Returns the discarded signals so a caller can keep a coarse "stale" mark.
    @discardableResult public func invalidate() -> UInt32 {
        WMBDeferredSignalsInvalidate(storage)
    }
}
