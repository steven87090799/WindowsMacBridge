import ApplicationServices
import BridgeCore
import Foundation

/// The AX element is an immutable reference to a window in the target process.
/// Only the AX worker reads it. The input callback copies the reference and gate.
struct FocusedWindowTarget: @unchecked Sendable {
    let processID: Int32
    let window: AXUIElement
    let work = SourceWorkGate()
    var finder: FinderActionTarget?

    static func read(from application: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}

/// Tracks only the frontmost App, without polling or reading AX in the input callback.
@MainActor final class ActiveWindowObserver {
    private final class Relay: @unchecked Sendable {
        weak var observer: ActiveWindowObserver?
        init(_ observer: ActiveWindowObserver) { self.observer = observer }
    }

    private final class Registration: @unchecked Sendable {
        let application: AXUIElement
        let observer: AXObserver
        let relay: Relay
        init(application: AXUIElement, observer: AXObserver, relay: Relay) {
            self.application = application; self.observer = observer; self.relay = relay
        }
        func start() {
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        func stop() {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        deinit { stop() }
    }

    private var processID: Int32 = 0
    private var registration: Registration?
    private var revision: UInt64 = 0
    private var reading = false
    private var finder = false
    private var attempts = 0
    private var retry: Task<Void, Never>?
    private let onChange: @MainActor (FocusedWindowTarget?) -> Void

    init(onChange: @escaping @MainActor (FocusedWindowTarget?) -> Void) { self.onChange = onChange }

    func follow(processID: Int32, finder: Bool = false) {
        guard self.processID != processID || self.finder != finder else {
            if processID > 0, registration == nil, retry == nil, !reading {
                attempts = 0; refresh()
            }
            return
        }
        self.finder = finder
        self.processID = processID
        registration?.stop()
        registration = nil
        invalidateTarget()
        // Cancel the old authority immediately, coalesce transient foreground switches.
        guard processID > 0 else { return }
        let expected = revision
        DispatchQueue.main.async { [weak self] in
            guard let self, self.revision == expected else { return }
            self.refresh()
        }
    }

    private func invalidateTarget() {
        retry?.cancel(); retry = nil; attempts = 0
        revision &+= 1
        onChange(nil)
    }

    func refreshAfterInput() {
        guard processID > 0 else { return }
        invalidateTarget()
        refresh()
    }

    private func focusChanged(_ relay: Relay) {
        guard registration?.relay === relay else { return }
        invalidateTarget()
        refresh()
    }

    private func refresh() {
        guard processID > 0, !reading else { return }
        reading = true
        let pid = processID, expected = revision, trackFinder = finder
        let existing = registration, relay = existing?.relay ?? Relay(self)
        Task { [weak self] in
            let (candidate, window) = await Task.detached(priority: .userInitiated) {
                let candidate = existing ?? Self.register(processID: pid, relay: relay, finder: trackFinder)
                let window = candidate.flatMap { FocusedWindowTarget.read(from: $0.application) }
                return (candidate, window.map { element in
                    FocusedWindowTarget(processID: pid, window: element,
                        finder: trackFinder ? FinderActionTarget.capture(pid: pid, window: element)?.target : nil)
                })
            }.value
            guard let self else { return }
            reading = false
            guard expected == revision else { refresh(); return }
            if registration == nil {
                registration = candidate
                registration?.start()
            }
            onChange(window)
            if (candidate == nil || window == nil || (trackFinder && window?.finder == nil)), attempts < 3 {
                let delay = [150, 500, 1500][attempts]
                attempts += 1
                retry = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard let self, !Task.isCancelled, revision == expected else { return }
                    retry = nil; refresh()
                }
            }
        }
    }

    nonisolated private static func register(processID: Int32, relay: Relay, finder: Bool) -> Registration? {
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, 0.05)
        var observer: AXObserver?
        guard AXObserverCreate(processID, { _, _, _, info in
            guard let info else { return }
            let relay = Unmanaged<Relay>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { relay.observer?.focusChanged(relay) }
        }, &observer) == .success, let observer,
              AXObserverAddNotification(observer, application, kAXFocusedWindowChangedNotification as CFString,
                                        Unmanaged.passUnretained(relay).toOpaque()) == .success else { return nil }
        if finder {
            for name in [kAXFocusedUIElementChangedNotification, kAXSelectedChildrenChangedNotification,
                         kAXSelectedRowsChangedNotification, kAXTitleChangedNotification, kAXLayoutChangedNotification] {
                _ = AXObserverAddNotification(observer, application, name as CFString,
                                              Unmanaged.passUnretained(relay).toOpaque())
            }
        }
        return Registration(application: application, observer: observer, relay: relay)
    }
}
