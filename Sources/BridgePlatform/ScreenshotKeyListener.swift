import Foundation
import ApplicationServices
import Carbon
import BridgeCore

/// One annotated head tap for Windows and native chords. The loop owns its
/// callback context until it exits. Never wait for AppKit or the main queue.
final class ScreenshotKeyListener: @unchecked Sendable {
    enum Message: Sendable {
        case capture(ScreenshotKind, SourceWorkToken?, UInt64, UInt64, UInt64)
        case escape(ScreenshotCaptureLifecycle.Token)
        case disabled, released
    }
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var source: CFRunLoopSource?
    private var stopped = false
    private var runtimePolicy: RuntimePolicySnapshot?
    private var enabled = false
    private var activeRegion: ScreenshotCaptureLifecycle.Token?
    private var focusRevision: UInt64 = 0
    let inbox = ScreenshotKeyInbox()
    func trackRegion(_ token: ScreenshotCaptureLifecycle.Token?) { lock.withLock { activeRegion = token } }
    func focusChanged(_ revision: UInt64) { lock.withLock { focusRevision = revision } }
    func releaseNeutralKeys(_ down: Set<UInt16>) { lock.withLock { nativeHeld.releaseNeutralKeys(down) } }
    private var awaitingNeutral = false
    private var shortcut = ScreenshotShortcut()
    private var nativeHeld = NativeScreenshotPresses()
    private var physicalPreferences = [DeviceInputPreference]()
    private var inputRouting = InputRoutingSnapshot()
    private var send: (@Sendable (Message) -> Void)?
    private var epoch: UInt64 { runtimePolicy?.generation ?? 0 }
    var empty: Bool { lock.withLock { nativeHeld.isEmpty } }

    func update(policy: RuntimePolicySnapshot?, enabled: Bool, shortcut: ScreenshotShortcut,
                routing: InputRoutingSnapshot, preferences: [DeviceInputPreference], neutral: Bool?,
                send: @escaping @Sendable (Message) -> Void) {
        lock.withLock {
            self.enabled = enabled
            self.shortcut = shortcut
            runtimePolicy = policy
            inputRouting = routing
            physicalPreferences = preferences
            if let neutral { awaitingNeutral = neutral }
            let held = !nativeHeld.isEmpty
            nativeHeld.discardRevokedSources()
            self.send = send
            if !enabled && held && nativeHeld.isEmpty { send(.released) }
        }
    }
    func start(_ port: CFMachPort) -> Bool {
        guard let next = CFMachPortCreateRunLoopSource(nil, port, 0) else { return false }
        source = next
        let thread = Thread { [self] in
            let current = CFRunLoopGetCurrent()
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            loop = current
            CFRunLoopAddSource(current, source, .commonModes)
            lock.unlock()
            CFRunLoopRun()
            withExtendedLifetime(self) { CFRunLoopRemoveSource(current, source, .commonModes) }
        }
        thread.name = "WindowsMacBridge.ScreenshotKeys"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }
    func stop() {
        lock.withLock {
            stopped = true
            if let loop { CFRunLoopStop(loop) }
        }
    }

    func consume(_ type: CGEventType, event: CGEvent,
                 secureInput: @autoclosure () -> Bool = IsSecureEventInputEnabled()) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.withLock { send?(.disabled) }
            return false
        }
        guard !EventRewriter.isGeneratedByBridge(event) else {
            return false
        }
        guard type == .flagsChanged || type == .keyDown || type == .keyUp else { return false }
        let key = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        guard type == .flagsChanged || key == 1 || key == 105 || key == 20 || key == 21 || key == 53 else { return false }
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return false }
        let evidence = InputOriginEvidence(processID: Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
                                           stateID: event.getIntegerValueField(.eventSourceStateID))
        if type == .flagsChanged {
            // The policy transition sampled HID state. Only its own release can clear it.
            if evidence.isSystemHID && InputEngine.modifiers(event.flags).isEmpty { awaitingNeutral = false }
            return false
        }
        if key == 53 {
            if enabled, type == .keyDown, evidence.isSystemHID,
               event.getIntegerValueField(.keyboardEventAutorepeat) == 0, !secureInput() {
                if let activeRegion {
                    // The running native selector decides whether Esc cancelled it.
                    send?(.escape(activeRegion))
                } else {
                    // Esc can precede the main-queue wake while the UI is busy.
                    // Never save it up to cancel a future selection.
                    inbox.cancelPendingLocalRegion(epoch: epoch, focus: focusRevision, at: event.timestamp)
                }
            }
            return false
        }
        let origin = inputRouting.classify(evidence, physicalBackend: runtimePolicy?.input.backend ?? .eventTap)
        let captureSource: SourceWorkToken?
        switch origin {
        case .physicalFallback: captureSource = nil
        case .universalControl:
            guard let producer = inputRouting.producers.first(where: { $0.processID == evidence.processID }) else {
                return false
            }
            captureSource = .init(producer: producer)
        case .virtualPassThrough where evidence.isSystemHID && runtimePolicy?.input.backend == .deviceHID:
            captureSource = nil
        default: return false
        }
        let scope = BackendCapabilities.eventTap.supports(runtimePolicy?.input.deviceScope ?? .allKeyboards, preferences: physicalPreferences)
        let flags = InputEngine.modifiers(event.flags)
        let kind: ScreenshotKind?
        if (key == 20 || key == 21) && flags == [.command, .shift] {
            kind = key == 20 ? .fullScreen : .region
        } else if runtimePolicy?.input.backend == .deviceHID || origin == .physicalFallback {
            kind = WindowsScreenshotShortcuts.match(key: key, modifiers: flags,
                windowsKey: shortcut.windowsKeyModifier, printScreen: shortcut.printScreenBehavior)
        } else { kind = nil }
        let target = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        let foreground = runtimePolicy?.input.foreground.processID ?? 0
        let localDelivery = kind.map { DestinationSemanticPolicy.acceptsScreenshotDelivery(
            target: target, foreground: foreground, kind: $0) } ?? false
        let allowed = enabled && scope && !awaitingNeutral && localDelivery && !secureInput()
        let held = !nativeHeld.isEmpty
        let decision = nativeHeld.handle(key: key, evidence: evidence, source: captureSource, isDown: type == .keyDown,
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, allowsCapture: allowed,
            timestamp: event.timestamp)
        if !enabled && held && nativeHeld.isEmpty { send?(.released) }
        if decision == .capture, let kind {
            let now = DispatchTime.now().uptimeNanoseconds
            let stamp = event.timestamp == 0 ? now : min(now, event.timestamp)
            send?(.capture(kind, captureSource, epoch, focusRevision, stamp))
        }
        return decision != .passThrough
    }
}

/// One pending capture and one main-queue wake per listener. An old wake can
/// never drain the replacement listener's mailbox. Esc is a hint for one job.
final class ScreenshotKeyInbox: @unchecked Sendable {
    struct Request: Sendable {
        let kind: ScreenshotKind
        let source: SourceWorkToken?
        let epoch: UInt64
        let focus: UInt64
        let timestamp: UInt64
        func current(at now: UInt64) -> Bool { now >= timestamp && now - timestamp < 600_000_000 }
    }
    struct Batch: Sendable {
        var capture: Request?
        var escape: ScreenshotCaptureLifecycle.Token?
        var released = false, disabled = false, rejected = false
    }
    private let lock = NSLock()
    private var pending = Batch()
    private var scheduled = false
    func cancelPendingLocalRegion(epoch: UInt64, focus: UInt64, at timestamp: UInt64) {
        lock.withLock {
            guard let request = pending.capture, request.kind == .region, request.source == nil,
                  request.epoch == epoch, request.focus == focus,
                  timestamp == 0 || timestamp >= request.timestamp else { return }
            pending.capture = nil
            pending.rejected = false
            // The existing wake still drains disable/release signals and can
            // carry a fresh shortcut if it arrives before take().
        }
    }
    func offer(_ message: ScreenshotKeyListener.Message) -> Bool {
        lock.withLock {
            switch message {
            case let .capture(kind, source, epoch, focus, timestamp):
                if pending.capture != nil { pending.rejected = true }
                else { pending.capture = .init(kind: kind, source: source, epoch: epoch, focus: focus, timestamp: timestamp) }
            case .escape(let token): pending.escape = token
            case .disabled: pending.disabled = true
            case .released: pending.released = true
            }
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
    }
    func take() -> Batch {
        lock.withLock {
            defer { pending = Batch(); scheduled = false }
            return pending
        }
    }
}
