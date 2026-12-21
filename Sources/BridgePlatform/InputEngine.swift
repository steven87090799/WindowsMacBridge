import AppKit
import ApplicationServices
import Carbon
import BridgeCore

public struct EngineConfiguration: Equatable, Sendable {
    public var context = ApplicationContext()
    public var recipients: [Int32: ApplicationContext] = [:]
    public var enabled = false
    public var sessionActive = true
    public var nativeMappingAwaitingNeutral = false
    /// Policy is blocked only by Secure Input; keep the tap to observe its end.
    public var observesSecureInputEnd = false
    public var needsEventTap: Bool { sessionActive && (enabled || nativeMappingAwaitingNeutral || observesSecureInputEnd) }
    public var layoutSupported = false
    public var diagnostics = false
    public var restartToken: UInt64 = 0
    public var keyboardScope: KeyboardScope = .allKeyboards
    public var finderEnabled = false
    public var finderPermanentDeleteEnabled = false
    public var textNavigationEnabled = true
    public var altF4Enabled = false
    public var windowsKeyModifier: WindowsKeyModifier = .option
    public var macBookFnControlSwap = false
    public var winRunEnabled = false
    public var winSettingsEnabled = false
    public var winTaskViewEnabled = false
    public var finderBrightnessEnterEnabled = false
    public var screenshotEnabled = false
    public var printScreenBehavior: PrintScreenBehavior = .snipping
    public var generation: UInt64 = 0
    public var runtimePolicy: RuntimePolicySnapshot?
    public var physicalBackend: InputBackend = .eventTap
    public var inputRouting = InputRoutingSnapshot()
    public var deviceInputs: [DeviceInputPreference] = []
    public var awaitingRawHIDTransport = false
    public var acceptsDestinationHID: Bool { destinationSemantics && !awaitingRawHIDTransport }
    public var hostAllowsTranslation: Bool {
        physicalBackend != .deviceHID || runtimePolicy?.input.manualPassThrough != true
    }
    public var destinationSemantics: Bool {
        physicalBackend == .deviceHID && keyboardScope == .allKeyboards &&
            !deviceInputs.contains { $0.experience == .nativeMac }
    }
    public var usesNativePhysicalMapping: Bool {
        physicalBackend == .eventTap || HIDCapturePolicy.requiresNativePassThrough(
            mode: context.mode, layoutSupported: layoutSupported, transportOnly: destinationSemantics)
    }
    public func preservesModifiers(from previous: Self) -> Bool {
        guard let runtimePolicy, let oldPolicy = previous.runtimePolicy,
              runtimePolicy.generation == generation, oldPolicy.generation == previous.generation,
              runtimePolicy.input.foreground == context, oldPolicy.input.foreground == previous.context,
              runtimePolicy.preservesModifiers(from: oldPolicy),
              usesNativePhysicalMapping == previous.usesNativePhysicalMapping else { return false }
        var normalized = self
        normalized.context = previous.context; normalized.generation = previous.generation
        normalized.recipients = previous.recipients
        normalized.layoutSupported = previous.layoutSupported
        normalized.runtimePolicy = previous.runtimePolicy
        return normalized == previous
    }
    public init() {}
}

public struct DiagnosticRecord: Equatable, Sendable, Identifiable {
    public let id: UInt64
    public let rule: String
    public let application: String
    public let microseconds: Double
    public var detail: String? = nil
}

public struct EngineStatus: Equatable, Sendable {
    public var accessibility = false
    public var listenAccess = false
    public var postAccess = false
    public var secureInput = false
    public var tapActive = false
    public var awaitingNeutral = true
    public var modifierWaitTimedOut = false
    public var fault: String?
    public var emergencyPaused = false
    public var manualPassThrough = false
    public var backendIssue: String?
    public var actionStatus = ""
    public var processed: UInt64 = 0
    public var translated: UInt64 = 0
    public var maxMicroseconds: Double = 0
    public var pointerMaxMicroseconds: Double = 0
    public var suppressedReleases: UInt64 = 0
    public var diagnostics: [DiagnosticRecord] = []
    public init() {}
}

/// All mutable fields are protected by lock. A reader already holding the
/// current publication only checks its atomic gate, never the UI/status lock.
final class EngineMailbox: @unchecked Sendable {
    enum Read {
        case current
        case changed(EngineConfiguration, UInt64, SourceWorkGate)
        case retry
        case stopped
    }

    fileprivate let lock: NSLock
    fileprivate private(set) var configuration = EngineConfiguration()
    fileprivate private(set) var revision: UInt64 = 0
    private var publication = SourceWorkGate()
    fileprivate var status = EngineStatus()
    fileprivate private(set) var stopping = false
    fileprivate var drainedRevision: UInt64?
    fileprivate var finished = false
    fileprivate var runLoop: CFRunLoop?
    fileprivate var maintenanceSource: CFRunLoopSource?
    /// A lifecycle/host request: re-read permissions now, not on the key-edge budget.
    fileprivate var authorizationCheckRequested = true

    init(lock: NSLock = NSLock()) { self.lock = lock }

    func read(after applied: SourceWorkGate?, waitingForMailbox: Bool) -> Read {
        // A host snapshot, wake or identical settings update cannot invalidate
        // a shortcut. A coalesced maintenance wake always takes the lock.
        if !waitingForMailbox, applied?.isCurrentWithoutWaiting == true { return .current }
        if waitingForMailbox { lock.lock() }
        else if !lock.try() { return .retry }
        defer { lock.unlock() }
        if stopping { return .stopped }
        if applied === publication { return .current }
        return .changed(configuration, revision, publication)
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopping = true
        publication.invalidate()
    }

    func publish(_ next: EngineConfiguration) -> (previous: EngineConfiguration, cancel: Bool)? {
        lock.lock(); defer { lock.unlock() }
        let previous = configuration
        guard !stopping, previous != next else { return nil }
        // Revoke the old snapshot before replacing the policy. Callbacks that
        // race this write must defer to maintenance, never use stale settings.
        publication.invalidate()
        let cancel = previous.context != next.context || previous.enabled != next.enabled ||
            previous.generation != next.generation ||
            previous.sessionActive != next.sessionActive || previous.keyboardScope != next.keyboardScope ||
            previous.finderEnabled != next.finderEnabled || previous.layoutSupported != next.layoutSupported ||
            previous.finderPermanentDeleteEnabled != next.finderPermanentDeleteEnabled ||
            previous.textNavigationEnabled != next.textNavigationEnabled ||
            previous.altF4Enabled != next.altF4Enabled ||
            previous.windowsKeyModifier != next.windowsKeyModifier ||
            previous.winRunEnabled != next.winRunEnabled ||
            previous.winSettingsEnabled != next.winSettingsEnabled ||
            previous.winTaskViewEnabled != next.winTaskViewEnabled ||
            previous.restartToken != next.restartToken || previous.physicalBackend != next.physicalBackend
        configuration = next
        revision &+= 1
        publication = SourceWorkGate()
        if cancel || previous.runtimePolicy != next.runtimePolicy { authorizationCheckRequested = true }
        return (previous, cancel)
    }
}

/// @unchecked Sendable is confined here: mutable event state belongs exclusively to run().
/// Only mailbox methods are callable across threads. No actor hops or I/O inside callback.
public final class InputEngine: @unchecked Sendable {
    // WindowServer resolves Control-click before annotated delivery. Keep the
    // entire pointer gesture at session entry. Keyboard routing still needs
    // the annotated recipient and must never consume an early pointer event.
    enum TapKind {
        case keyboard, pointer
        var location: CGEventTapLocation {
            self == .pointer ? .cgSessionEventTap : .cgAnnotatedSessionEventTap
        }
        var mask: CGEventMask {
            self == .pointer ? MouseSelectionRewriter.events : KeyboardEventTapCoverage.requiredEvents
        }
        var placement: CGEventTapPlacement {
            self == .pointer ? .headInsertEventTap : .tailAppendEventTap
        }
    }
    private let mailbox = EngineMailbox()
    private var configuration = EngineConfiguration()
    private var revision: UInt64 = .max
    private var processor = KeyboardEventProcessor()
    private var deliveryContext: ApplicationContext?
    private var appSwitch = NativeAppSwitchLatch()
    private var remote = RemoteSourceRouter()
    private var mouseSelection = MouseSelectionRewriter()
    public let producerInbox = InputProducerInbox()
    public let recipientInbox = InputProducerInbox()
    public let calibrationInbox = RemoteCalibrationInbox()
    private var recovery = RecoveryPolicy()
    private var status = EngineStatus()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var pointerTap: CFMachPort?
    private var pointerSource: CFRunLoopSource?
    private var maintenanceSource: CFRunLoopSource?
    private var inputAuthorizationCheckRequested = false
    private var lastTrust = false
    private var lastPostAccess = false
    private var lastListenAccess = false
    private var lastSecure = false
    private var lastSessionActive = true
    private var lastRestart: UInt64 = 0
    private var attemptedStart = false
    private var needsRecreation = false
    private let marker: Int64
    private let actions: ShortcutActionDispatcher
    private var diagnostics = InputDiagnostics()
    private var publishedDiagnosticRevision: UInt64 = .max
    private var actionEpoch: UInt64 = 0
    private var tapAuthorizationFault = false
    private var policyGeneration: UInt64 = 0
    private var expiryTimer: Timer?
    private var expiryDeadline: Double?
    private var modifierRetry = ModifierReleaseRetry()
    private var heldModifierDeadline: Double?
    /// Sample ordinary local edges after the callback. Permission reads (AX, Input
    /// Monitoring, posting) on that path run at most once per interval; every
    /// configuration change, host maintenance and tap-disable event forces one.
    /// Secure Input is still checked on every event in the callback itself.
    static let keyEdgeAuthorizationInterval = 1.0
    private var lastAuthorizationCheck = -Double.infinity
    private var keyEdgeWake = false
    private var lastCounterTick = -Double.infinity
    private var diagnosticDelivery: Timer?
    private var recentRecipients = [(Int32, Double)](repeating: (0, 0), count: 16)
    private var nextRecipient = 0

    private func requestRecipient(_ pid: Int32, keyboard: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let interval = configuration.recipients[pid] == nil ? 0.5 : 10.0
        guard pid > 0, !recentRecipients.contains(where: { $0.0 == pid && now - $0.1 < interval }),
              recipientInbox.observe(pid, isKeyboard: keyboard) else { return }
        recentRecipients[nextRecipient] = (pid, now)
        nextRecipient = (nextRecipient + 1) % recentRecipients.count
        notifyActivity()
    }
    private var activityHandler: (@MainActor @Sendable () -> Void)?
    private let activityMailbox = DeferredSignalMailbox()
    /// Fixed ring of recently reported synthetic producers. An append-only list
    /// filled after 32 short-lived posters and then hid new remote hosts until
    /// a restart or session change.
    struct ProducerReport {
        let observation: InputProducerInbox.Observation
        let time: Double
    }
    private var observedProducers = [ProducerReport?](repeating: nil, count: 32)
    private var observedProducerNext = 0
    @MainActor public func setActivityHandler(_ handler: @escaping @MainActor @Sendable () -> Void) {
        activityHandler = handler
        actions.onStatusChange = { [weak self] in self?.wake() }
    }
    private func notifyActivity() {
        guard activityMailbox.offer(1) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activityMailbox.take() != 0 else { return }
            MainActor.assumeIsolated { self.activityHandler?() }
        }
    }
    // Physical fallback + 16 incoming-source ledgers and their app-switch modifiers.
    private var releases = [(UInt16, Modifiers, Int32)?](repeating: nil, count: 17 * 128 + 17)
    private var releaseCount = 0
    private var appliedPublication: SourceWorkGate?
    private var policyReadable: Bool { appliedPublication?.isCurrentWithoutWaiting == true }
    private var actionAuthority = SourceWorkGate()

    public init() {
        let marker = EventRewriter.generatedEventMarker
        self.marker = marker; actions = ShortcutActionDispatcher(marker: marker)
        // Compile every table before an event callback can run.
        _ = RuleEngine.finder
        _ = RuleEngine.browserCommandAlt; _ = RuleEngine.finderCommandAlt; _ = RuleEngine.finderExtras
        _ = RuleEngine.textNavigation; _ = RuleEngine.system; _ = RuleEngine.systemExtras
    }
    @MainActor public func setScreenshotFocusHandler(_ handler: @escaping @MainActor () -> Void) {
        actions.onFocusChange = handler
    }
    @MainActor public func bindScreenshotFocus(to manager: ScreenshotManager) {
        manager.bindCaptureTarget(actions)
        setScreenshotFocusHandler { [weak manager] in manager?.focusChanged() }
    }
    @MainActor public func setScreenshotHandler(_ handler: @escaping @MainActor @Sendable (ScreenshotKind, SourceWorkToken?) -> Void) {
        actions.onScreenshot = handler
    }
    @MainActor public func observeActiveWindow(processID: Int32, finder: Bool = false) {
        actions.observeActiveWindow(processID: processID, finder: finder)
    }
    /// Invoke once per instance, by the owning lifecycle coordinator.
    public func start() {
        Thread { [self] in
            run()
            mailbox.lock.lock(); mailbox.finished = true; mailbox.lock.unlock()
        }.start()
    }
    /// The disabled policy must have actually reached the input thread.
    /// A snapshot from an older pause is not a shutdown acknowledgement.
    public var hasDrainedInput: Bool {
        mailbox.lock.lock(); defer { mailbox.lock.unlock() }
        return mailbox.finished || (mailbox.drainedRevision == mailbox.revision && !mailbox.configuration.needsEventTap)
    }
    private var finished: Bool {
        mailbox.lock.lock(); defer { mailbox.lock.unlock() }
        return mailbox.finished
    }
    public func stopAndWait() async {
        stop()
        let limit = ContinuousClock.now.advanced(by: .milliseconds(500))
        while !finished && ContinuousClock.now < limit {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
        }
    }
    public func update(_ configuration: EngineConfiguration) {
        guard let (previous, cancel) = mailbox.publish(configuration) else { return }
        if cancel { actions.cancelPending() }
        else if previous.deviceInputs != configuration.deviceInputs ||
            previous.acceptsDestinationHID != configuration.acceptsDestinationHID { actions.cancelLocalPending() }
        wake()
    }
    public func snapshot() -> EngineStatus {
        mailbox.lock.lock(); defer { mailbox.lock.unlock() }
        return mailbox.status
    }
    /// Reuse the host's existing lifecycle observation when physical input is owned by HID.
    public func maintain() {
        mailbox.lock.lock(); mailbox.authorizationCheckRequested = true; mailbox.lock.unlock()
        wake()
    }
    static func authorizationCheckDue(requested: Bool, keyEdgeOnly: Bool, now: Double, last: Double) -> Bool {
        requested || !keyEdgeOnly || now - last >= keyEdgeAuthorizationInterval
    }
    public func stop() {
        mailbox.stop()
        actions.cancelPending(disable: true)
        wake()
    }

    private func wake() {
        mailbox.lock.lock()
        let loop = mailbox.runLoop, source = mailbox.maintenanceSource
        mailbox.lock.unlock()
        guard let loop, let source else { return }
        CFRunLoopSourceSignal(source)
        CFRunLoopWakeUp(loop)
    }

    /// The input thread can signal its own source without taking the host lock.
    private func requestInputTick() {
        guard let maintenanceSource else { return }
        CFRunLoopSourceSignal(maintenanceSource)
        CFRunLoopWakeUp(CFRunLoopGetCurrent())
    }

    private func run() {
        Thread.current.name = "WindowsMacBridge.Input"
        let loop = CFRunLoopGetCurrent()
        // The source keeps the inactive loop alive, and coalesces host and key wakes.
        var context = CFRunLoopSourceContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        context.perform = { info in
            guard let info else { return }
            let engine = Unmanaged<InputEngine>.fromOpaque(info).takeUnretainedValue()
            autoreleasepool { engine.tick() }
        }
        let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)!
        maintenanceSource = source
        CFRunLoopAddSource(loop, source, .commonModes)
        mailbox.lock.lock()
        mailbox.runLoop = loop; mailbox.maintenanceSource = source
        mailbox.lock.unlock()
        autoreleasepool { tick() }
        mailbox.lock.lock(); let stopping = mailbox.stopping; mailbox.lock.unlock()
        if !stopping { CFRunLoopRun() }
        expiryTimer?.invalidate(); expiryTimer = nil
        diagnosticDelivery?.invalidate(); diagnosticDelivery = nil
        queueReleases(); deliverReleases()
        mailbox.lock.lock()
        mailbox.runLoop = nil; mailbox.maintenanceSource = nil
        mailbox.lock.unlock()
        CFRunLoopSourceInvalidate(source)
        maintenanceSource = nil
        destroyTap()
        actionAuthority.invalidate()
        actions.update(context: .init(), enabled: false, waitForLock: true)
    }

    private func readConfiguration(waitingForMailbox: Bool) {
        let next: EngineConfiguration
        switch mailbox.read(after: appliedPublication, waitingForMailbox: waitingForMailbox) {
        case .current, .stopped: return
        case .retry: requestInputTick(); return
        case .changed(let value, let version, let publication):
            next = value
            revision = version
            appliedPublication = publication
        }

        let deviceChanged = configuration.deviceInputs != next.deviceInputs ||
            configuration.acceptsDestinationHID != next.acceptsDestinationHID
        let pointerSourcesChanged = configuration.inputRouting.producers != next.inputRouting.producers
        let deliveryChanged = configuration.destinationSemantics != next.destinationSemantics
        let oldTarget = deliveryContext ?? configuration.context
        let refreshed = DestinationSemanticPolicy.context(target: oldTarget.processID, foreground: next.context,
                                                          recipients: next.recipients)
        // A formerly known recipient can disappear before its PID is reused.
        // The provisional clipboard-only context cannot accept that process's up.
        let lostIdentity = refreshed?.clipboardOnly == true && configuration.recipients[oldTarget.processID] != nil
        let replaced = lostIdentity || refreshed?.replacesProcess(oldTarget) == true
        let recipientChanged = deliveryContext != nil && configuration.context == next.context && refreshed != oldTarget
        let preserveModifiers = !replaced && (next.preservesModifiers(from: configuration) || recipientChanged &&
            configuration.generation == next.generation && !deviceChanged)
        if deviceChanged {
            mouseSelection.invalidate()
        } else if pointerSourcesChanged {
            mouseSelection.reconcileSources(from: configuration.inputRouting, to: next.inputRouting)
        }
        if replaced {
            queueReleases()
            // A key-up intended for the deceased process cannot be posted to
            // the new occupant. Global app-switch modifier cleanup still runs.
            for i in 0..<releaseCount {
                if let (key, _, pid) = releases[i], key != 54, key != 55, pid == oldTarget.processID {
                    releases[i] = nil
                    status.suppressedReleases &+= 1
                }
            }
            processor.invalidate()
            actionEpoch &+= 1
        } else if recipientChanged {
            queueReleases(invalidateRemote: false, invalidateMouse: false)
        }
        if configuration.context != next.context { deliveryContext = nil }
        else if recipientChanged { deliveryContext = refreshed }
        if configuration.restartToken != next.restartToken ||
            configuration.sessionActive != next.sessionActive ||
            configuration.nativeMappingAwaitingNeutral != next.nativeMappingAwaitingNeutral ||
            configuration.enabled != next.enabled {
            modifierRetry = ModifierReleaseRetry()
            heldModifierDeadline = nil
        }
        configuration = next

        if configuration.restartToken != lastRestart || configuration.sessionActive != lastSessionActive {
            for i in observedProducers.indices { observedProducers[i] = nil }
        }
        if deliveryChanged { needsRecreation = true; attemptedStart = false }
        if deviceChanged {
            processor.drainTranslatedReleases { key, flags, pid in
                guard releaseCount < releases.count else { status.suppressedReleases &+= 1; return }
                releases[releaseCount] = (key, flags, pid); releaseCount += 1
            }
            processor.invalidate()
        }
        if policyGeneration != configuration.generation {
            queueReleases(invalidateRemote: !preserveModifiers, invalidateMouse: !preserveModifiers)
            policyGeneration = configuration.generation; actionEpoch &+= 1
            if !preserveModifiers { processor.invalidate() }
        }
        if lastRestart != configuration.restartToken {
            lastRestart = configuration.restartToken
            status.fault = nil; tapAuthorizationFault = false; status.emergencyPaused = false
            recovery.reset(); attemptedStart = false
            needsRecreation = true
            processor.invalidate()
            processor.resumeManualPassThrough()
            actionEpoch &+= 1
        }
        diagnostics.configure(enabled: configuration.diagnostics, now: ProcessInfo.processInfo.systemUptime)
        configureProcessor(preservingModifiersOnAppChange: preserveModifiers)
    }

    private func queueReleases(invalidateRemote: Bool = true, invalidateMouse: Bool = true) {
        if invalidateMouse { mouseSelection.invalidate() }
        appSwitch.drain { key, flags, pid in
            guard releaseCount < releases.count else { status.suppressedReleases &+= 1; return }
            releases[releaseCount] = (key, flags, pid); releaseCount += 1
        }
        processor.drainTranslatedReleases { key, flags, pid in
            guard releaseCount < releases.count else { status.suppressedReleases &+= 1; return }
            releases[releaseCount] = (key, flags, pid); releaseCount += 1
        }
        if invalidateRemote {
            remote.invalidate { key, flags, pid in
                guard releaseCount < releases.count else { status.suppressedReleases &+= 1; return }
                releases[releaseCount] = (key, flags, pid); releaseCount += 1
            }
        }
    }
    private func deliverReleases() {
        guard releaseCount > 0 else { return }
        let allowed = configuration.sessionActive && !IsSecureEventInputEnabled() && CGPreflightPostEventAccess()
        if !allowed { status.suppressedReleases &+= UInt64(releaseCount) }
        for i in 0..<releaseCount {
            if allowed, let (key, flags, pid) = releases[i] {
                if key == 54 || key == 55 {
                    NativeSessionEmitter.prepare(type: .flagsChanged, keyCode: key, modifiers: flags, marker: marker)?.post(tap: .cgSessionEventTap)
                } else if pid > 0, let up = NativeSessionEmitter.prepare(type: .keyUp, keyCode: key, modifiers: flags, marker: marker) {
                    up.postToPid(pid)
                }
            }
            releases[i] = nil
        }
        releaseCount = 0
    }

    private func configureProcessor(preservingModifiersOnAppChange: Bool = false, maintenance: Bool = false) {
        let scopeSupported = configuration.physicalBackend != .eventTap || BackendCapabilities.eventTap.supports(configuration.keyboardScope, preferences: configuration.deviceInputs)
        status.backendIssue = !scopeSupported ? "指定鍵盤範圍／Native Mac 偏好需要裝置 HID；備援已停止實體快捷鍵翻譯，遠端來源保持獨立。" :
            configuration.physicalBackend == .deviceHID && !configuration.destinationSemantics ?
            "混合 Native Mac／Windows 裝置無法從接收事件區分 UC 來源；Finder／AX 操作保持停用。" : nil
        let active = configuration.enabled && configuration.hostAllowsTranslation && configuration.sessionActive &&
            status.accessibility && status.postAccess && hasInputAuthorization && !status.secureInput &&
            status.fault == nil && !status.emergencyPaused && scopeSupported
        let recipientContext = deliveryContext ?? configuration.context
        processor.configure(context: recipientContext,
                            enabled: active && (configuration.physicalBackend == .eventTap || configuration.acceptsDestinationHID), layoutSupported: configuration.layoutSupported,
                            controlsEnabled: active && configuration.physicalBackend == .eventTap, finderEnabled: configuration.finderEnabled,
                            finderPermanentDeleteEnabled: configuration.finderPermanentDeleteEnabled,
                            textNavigationEnabled: configuration.textNavigationEnabled,
                            altF4Enabled: configuration.altF4Enabled,
                            windowsKeyModifier: configuration.windowsKeyModifier,
                            winRunEnabled: configuration.winRunEnabled,
                            winSettingsEnabled: configuration.winSettingsEnabled,
                            winTaskViewEnabled: configuration.winTaskViewEnabled,
                            nativeAppSwitchEnabled: configuration.physicalBackend == .eventTap || configuration.destinationSemantics,
                            screenshotEnabled: configuration.screenshotEnabled,
                            printScreen: configuration.printScreenBehavior,
                            preservingModifiersOnAppChange: preservingModifiersOnAppChange)
        var sourcePolicy = SourceTranslationConfiguration()
        sourcePolicy.context = recipientContext
        sourcePolicy.enabled = configuration.enabled && configuration.hostAllowsTranslation && configuration.sessionActive &&
            status.accessibility && status.postAccess && hasInputAuthorization &&
            !status.secureInput && status.fault == nil && !status.emergencyPaused && !processor.manualPassThrough
        sourcePolicy.universalControlEnabled = active && (configuration.physicalBackend == .eventTap || configuration.destinationSemantics)
        sourcePolicy.layoutSupported = configuration.layoutSupported
        sourcePolicy.finderEnabled = configuration.finderEnabled
        sourcePolicy.finderPermanentDeleteEnabled = configuration.finderPermanentDeleteEnabled
        sourcePolicy.textNavigationEnabled = configuration.textNavigationEnabled
        sourcePolicy.altF4Enabled = configuration.altF4Enabled
        sourcePolicy.winRunEnabled = configuration.winRunEnabled; sourcePolicy.winSettingsEnabled = configuration.winSettingsEnabled
        sourcePolicy.winTaskViewEnabled = configuration.winTaskViewEnabled
        sourcePolicy.screenshotEnabled = configuration.screenshotEnabled
        sourcePolicy.printScreen = configuration.printScreenBehavior; sourcePolicy.generation = configuration.generation
        remote.update(configuration.inputRouting, configuration: sourcePolicy,
                      preservingModifiersOnAppChange: preservingModifiersOnAppChange) { key, flags, pid in
            guard releaseCount < releases.count else { status.suppressedReleases &+= 1; return }
            releases[releaseCount] = (key, flags, pid); releaseCount += 1
        }
        let applied = actions.update(context: configuration.context,
                           enabled: sourcePolicy.enabled && !processor.manualPassThrough,
                           finderEnabled: configuration.finderEnabled,
                           finderPermanentDeleteEnabled: configuration.finderPermanentDeleteEnabled,
                           epoch: actionEpoch, waitForLock: maintenance)
        if !applied {
            actionAuthority.invalidate()
            requestInputTick()
        } else if maintenance && !actionAuthority.isCurrent {
            actionAuthority = SourceWorkGate()
        }
    }

    private func tick() {
        // This run-loop read always takes the latest revision even when the
        // callback had to skip its eager read and wakes coalesced.
        readConfiguration(waitingForMailbox: true)
        mailbox.lock.lock()
        let stopping = mailbox.stopping
        let requested = mailbox.authorizationCheckRequested || inputAuthorizationCheckRequested
        mailbox.authorizationCheckRequested = false
        mailbox.lock.unlock()
        inputAuthorizationCheckRequested = false
        if stopping { queueReleases(); deliverReleases(); CFRunLoopStop(CFRunLoopGetCurrent()); return }
        if needsRecreation { destroyTap(); needsRecreation = false }

        let now = ProcessInfo.processInfo.systemUptime
        lastCounterTick = now
        let keyEdgeOnly = keyEdgeWake; keyEdgeWake = false
        if Self.authorizationCheckDue(requested: requested || tap == nil, keyEdgeOnly: keyEdgeOnly, now: now, last: lastAuthorizationCheck) {
            lastAuthorizationCheck = now
            status.accessibility = AXIsProcessTrusted()
            status.listenAccess = CGPreflightListenEventAccess()
            status.postAccess = CGPreflightPostEventAccess()
            status.secureInput = IsSecureEventInputEnabled()
        }
        remote.expire(at: ProcessInfo.processInfo.systemUptime) { key, flags, pid in
            guard releaseCount < releases.count else { status.suppressedReleases &+= 1; return }
            releases[releaseCount] = (key, flags, pid); releaseCount += 1
        }
        if status.accessibility != lastTrust || status.postAccess != lastPostAccess || status.listenAccess != lastListenAccess || status.secureInput != lastSecure ||
            configuration.sessionActive != lastSessionActive {
            queueReleases()
            processor.invalidate()
            actionEpoch &+= 1
            if (status.accessibility && !lastTrust) || (status.postAccess && !lastPostAccess) ||
                (status.listenAccess && !lastListenAccess) {
                attemptedStart = false
                if tapAuthorizationFault && status.accessibility && status.postAccess && status.listenAccess {
                    status.fault = nil; tapAuthorizationFault = false
                }
            }
            lastTrust = status.accessibility; lastSecure = status.secureInput
            lastPostAccess = status.postAccess
            lastListenAccess = status.listenAccess
            lastSessionActive = configuration.sessionActive
        }
        deliverReleases()
        if !configuration.needsEventTap || !status.accessibility || !status.postAccess || !hasInputAuthorization {
            destroyTap()
            attemptedStart = false
        } else if tap == nil && configuration.needsEventTap && !attemptedStart && status.fault == nil {
            attemptedStart = true
            createTap()
        }
        configureProcessor(maintenance: true)
        status.tapActive = tap.map { CGEvent.tapIsEnabled(tap: $0) } == true &&
            pointerTap.map { CGEvent.tapIsEnabled(tap: $0) } == true
        let mappingReady = maintainLocalInput(now: now)
        status.awaitingNeutral = processor.isAwaitingNeutral
        status.processed = processor.processedCount &+ remote.processedCount
        status.translated = processor.translatedCount &+ remote.translatedCount
        status.manualPassThrough = processor.manualPassThrough
        status.actionStatus = actions.status()
        diagnostics.expire(at: now)
        // Build diagnostics only when the ring changes; idle ticks allocate nothing here.
        if publishedDiagnosticRevision != diagnostics.revision {
            status.diagnostics = diagnostics.snapshot()
            publishedDiagnosticRevision = diagnostics.revision
        }
        mailbox.lock.lock()
        let previous = mailbox.status
        mailbox.status = status
        if !configuration.needsEventTap, tap == nil, pointerTap == nil, releaseCount == 0 {
            mailbox.drainedRevision = revision
        }
        mailbox.lock.unlock()
        if mappingReady || Self.requiresHostWake(previous: previous, next: status,
                                                 everyChange: diagnostics.isActive(at: now)) {
            notifyActivity()
        }
        scheduleExpiry()
    }
    /// Counters advance on every key edge. Waking the host for them ran a full
    /// MainActor tick (TCC reads, policy, registry, SwiftUI publish) per keystroke.
    /// They are still published with the next material change or on request.
    /// Live diagnostics need every change. A pending remap wakes separately
    /// when its modifiers are up, even if the last release event was lost.
    static func requiresHostWake(previous: EngineStatus, next: EngineStatus, everyChange: Bool) -> Bool {
        if everyChange { return previous != next }
        var before = previous, after = next
        before.pointerMaxMicroseconds = 0; after.pointerMaxMicroseconds = 0
        before.processed = 0; before.translated = 0; before.maxMicroseconds = 0
        after.processed = 0; after.translated = 0; after.maxMicroseconds = 0
        return before != after
    }
    private var hasInputAuthorization: Bool {
        status.listenAccess
    }
    /// Only the input run loop reads HID state here. Releasing a modifier is
    /// independent from releasing a letter, a remote stream or a seized device.
    private func maintainLocalInput(now: Double) -> Bool {
        let readable = configuration.sessionActive && status.listenAccess && !status.secureInput
        let active = readable && configuration.enabled && status.tapActive && status.accessibility &&
            status.postAccess && status.fault == nil && !status.emergencyPaused &&
            (configuration.physicalBackend == .eventTap || configuration.acceptsDestinationHID)
        let mapping = readable && configuration.nativeMappingAwaitingNeutral
        let waiting = active && processor.isAwaitingNeutral
        let staleModifier = active && heldModifierDeadline.map { now >= $0 } == true
        if !active || staleModifier { heldModifierDeadline = nil }
        let neutral = (mapping || waiting || staleModifier) && HardwareModifierGate.isNeutral()
        if active && neutral && (waiting || staleModifier) {
            processor.reconcileNeutralModifiers()
            // The native modifier is already up. Forget a missed switcher
            // edge without injecting a global modifier change.
            appSwitch = NativeAppSwitchLatch()
            heldModifierDeadline = nil
        }
        modifierRetry.update(waiting: (mapping || waiting) && !neutral, now: now)
        status.modifierWaitTimedOut = modifierRetry.timedOut
        if active && configuration.physicalBackend == .eventTap {
            let target = (deliveryContext ?? configuration.context).processID
            processor.checkPhysicalShortcuts(at: now, isDown: {
                CGEventSource.keyState(.hidSystemState, key: $0)
            }) { key, flags, pid in
                guard pid > 0, pid == target, releaseCount < releases.count else {
                    status.suppressedReleases &+= 1; return
                }
                releases[releaseCount] = (key, flags, pid); releaseCount += 1
            }
            deliverReleases()
        }
        return mapping && neutral
    }

    /// One shared one-shot timer for pending recovery, remote keys and diagnostics.
    /// This also releases diagnostic storage while input and the host are idle.
    private func scheduleExpiry() {
        var deadline = remote.nextExpiry
        func include(_ other: Double?) {
            if let other { deadline = min(deadline ?? other, other) }
        }
        include(diagnostics.deadline)
        include(modifierRetry.deadline)
        include(heldModifierDeadline)
        if status.tapActive && configuration.enabled && configuration.sessionActive &&
            configuration.physicalBackend == .eventTap && !status.secureInput &&
            !status.emergencyPaused && status.fault == nil {
            include(processor.nextPhysicalCheck)
        }
        if deadline == expiryDeadline, deadline == nil || expiryTimer?.isValid == true { return }
        expiryTimer?.invalidate(); expiryTimer = nil; expiryDeadline = deadline
        guard let deadline else { return }
        let timer = Timer(timeInterval: max(0.05, deadline - ProcessInfo.processInfo.systemUptime), repeats: false) { [weak self] _ in
            autoreleasepool { self?.expiryDeadline = nil; self?.tick() }
        }
        expiryTimer = timer; RunLoop.current.add(timer, forMode: .common)
    }

    private func createTap() {
        let keyboardCallback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<InputEngine>.fromOpaque(userInfo).takeUnretainedValue()
            return engine.handle(type, event: event, kind: .keyboard)
        }
        let pointerCallback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<InputEngine>.fromOpaque(userInfo).takeUnretainedValue()
            return engine.handle(type, event: event, kind: .pointer)
        }
        guard let keyboard = installTap(.keyboard, callback: keyboardCallback) else {
            tapAuthorizationFault = true
            status.fault = "鍵盤事件尚未就緒；請確認輔助功能與輸入監控。"
            return
        }
        (tap, source) = keyboard
        guard let pointer = installTap(.pointer, callback: pointerCallback) else {
            destroyTap()
            tapAuthorizationFault = true
            status.fault = "滑鼠事件尚未就緒；請確認輔助功能與輸入監控後重啟引擎。"
            return
        }
        (pointerTap, pointerSource) = pointer
        processor.invalidate()
    }

    private func installTap(_ kind: TapKind, callback: CGEventTapCallBack) -> (CFMachPort, CFRunLoopSource)? {
        guard let port = CGEvent.tapCreate(tap: kind.location, place: kind.placement, options: .defaultTap,
            eventsOfInterest: kind.mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return nil }
        guard let runSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard KeyboardEventTapCoverage.currentProcessIsVerified(tap: port, tapPoint: kind.location,
                                                                 requiredMask: kind.mask) else {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runSource, .commonModes)
            CFMachPortInvalidate(port)
            return nil
        }
        return (port, runSource)
    }

    private func destroyTap() {
        mouseSelection.invalidate()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
        if let pointerTap { CGEvent.tapEnable(tap: pointerTap, enable: false); CFMachPortInvalidate(pointerTap) }
        if let pointerSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), pointerSource, .commonModes) }
        pointerTap = nil; pointerSource = nil
        tap = nil; source = nil
    }

    private func handle(_ type: CGEventType, event: CGEvent, kind: TapKind) -> Unmanaged<CGEvent>? {
        let entered = DispatchTime.now().uptimeNanoseconds
        defer {
            let duration = Double(DispatchTime.now().uptimeNanoseconds - entered) / 1000
            if kind == .pointer { status.pointerMaxMicroseconds = max(status.pointerMaxMicroseconds, duration) }
            else { status.maxMicroseconds = max(status.maxMicroseconds, duration) }
        }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            inputAuthorizationCheckRequested = true
            queueReleases(); requestInputTick()
            processor.invalidate()
            actionEpoch &+= 1
            if configuration.enabled && configuration.sessionActive && status.accessibility &&
                !status.secureInput && !status.emergencyPaused && status.fault == nil &&
                recovery.mayRetry(at: ProcessInfo.processInfo.systemUptime),
                let disabled = kind == .pointer ? pointerTap : tap {
                CGEvent.tapEnable(tap: disabled, enable: true)
                if !CGEvent.tapIsEnabled(tap: disabled) { status.fault = "事件攔截恢復失敗；請重啟引擎。" }
            } else {
                status.fault = "Event Tap 已停用；請放開按鍵後重新啟動。"
            }
            configureProcessor()
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == marker { return Unmanaged.passUnretained(event) }
        // Secure Input can change without an App notification. Keep ONE native
        // check per real input event; never cache it only on focus changes.
        let secure = IsSecureEventInputEnabled()
        if secure != status.secureInput {
            queueReleases(); processor.invalidate(); status.secureInput = secure
            configureProcessor(); requestInputTick()
        }
        if secure { return Unmanaged.passUnretained(event) }
        readConfiguration(waitingForMailbox: false)
        // Secure/session gaps must never perform delayed cleanup by rewriting input.
        if status.secureInput || !configuration.sessionActive || !status.accessibility || !status.postAccess || !hasInputAuthorization {
            return Unmanaged.passUnretained(event)
        }
        let evidence = InputOriginEvidence(processID: Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID)),
                                           stateID: event.getIntegerValueField(.eventSourceStateID),
                                           ownEvent: event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()))
        let origin = configuration.inputRouting.classify(evidence, physicalBackend: configuration.physicalBackend)
        let isMouse = kind == .pointer
        if Self.shouldObserveProducer(evidence, origin: origin, routing: configuration.inputRouting,
                                      isKeyboard: !isMouse, recentlyReported: observedProducers, now: ProcessInfo.processInfo.systemUptime),
           producerInbox.observe(evidence.processID, isKeyboard: !isMouse) {
            if origin == .unknown {
                observedProducers[observedProducerNext] = ProducerReport(
                    observation: .init(processID: evidence.processID, isKeyboard: !isMouse), time: ProcessInfo.processInfo.systemUptime)
                observedProducerNext = (observedProducerNext + 1) % observedProducers.count
            }
            notifyActivity()
        }
        let recipient = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        if isMouse {
            if type == .leftMouseDown, configuration.finderEnabled, configuration.context.bundleID == "com.apple.finder" {
                actions.observeFinderNavigation()
            }
            let active = policyReadable && configuration.enabled && configuration.hostAllowsTranslation && status.fault == nil &&
                !status.emergencyPaused && !processor.manualPassThrough
            if active, type == .leftMouseDown, recipient > 0, recipient != configuration.context.processID {
                requestRecipient(recipient, keyboard: false)
            }
            var sourceModifiers: Modifiers?
            if active, case .remote(let index) = origin, !configuration.inputRouting.producers[index].independentFlags {
                sourceModifiers = remote.pointerModifiers(for: evidence, now: ProcessInfo.processInfo.systemUptime)
            }
            mouseSelection.apply(to: event, origin: origin, configuration: configuration, active: active,
                                 sourceModifiers: sourceModifiers)
            return Unmanaged.passUnretained(event)
        }
        let key = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        guard key != KeyboardEventProcessor.powerKey else { return Unmanaged.passUnretained(event) }
        let flags = Self.modifiers(event.flags)
        let trace = diagnostics.deadline != nil && diagnostics.isActive(at: ProcessInfo.processInfo.systemUptime) &&
            Self.tracesShortcutInput(type: type, key: key, flags: flags,
                isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        let traceStart = trace ? DispatchTime.now().uptimeNanoseconds : 0
        func tracedState() -> String {
            let state: (waiting: Bool, synchronized: Bool)?
            switch origin {
            case .remote, .universalControl: state = remote.diagnosticState(for: evidence)
            case .physicalFallback: state = (processor.isAwaitingNeutral, processor.modifiers.synchronized)
            default:
                state = !evidence.ownEvent && configuration.acceptsDestinationHID && evidence.isSystemHID ?
                    (processor.isAwaitingNeutral, processor.modifiers.synchronized) : nil
            }
            guard let state else { return "unavailable" }
            return "neutralWait=\(state.waiting),synchronized=\(state.synchronized)"
        }
        let traceBefore = trace ? tracedState() : ""
        let traceRawFlags = trace ? event.flags.rawValue : 0
        var traceResult = "source-filter"
        var tracePolicy: Bool?
        defer {
            if trace {
                // Bounded, opt-in metadata only. No characters, clipboard reads,
                // file I/O or claims of event-to-physical-device correlation.
                let route = InputDiagnostics.shortcutRoute(origin: origin, routing: configuration.inputRouting,
                    destination: tracePolicy == nil ? nil : (deliveryContext ?? configuration.context),
                    policyCurrent: tracePolicy)
                let detail = "key=\(key) type=\(type.rawValue) flags=\(flags.rawValue) rawFlags=0x\(String(traceRawFlags, radix: 16)) " +
                    "source=\(evidence.processID)/\(evidence.stateID) origin=\(origin) target=\(recipient) " +
                    "uptimeNs=\(traceStart) enabled=\(configuration.enabled) \(route) before=\(traceBefore) " +
                    "after=\(tracedState()) result=\(traceResult)"
                appendDiagnostic(rule: "input-shortcut", application: (deliveryContext ?? configuration.context).bundleID,
                    microseconds: Double(DispatchTime.now().uptimeNanoseconds - traceStart) / 1000, detail: detail)
                if diagnosticDelivery == nil {
                    let timer = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in
                        self?.diagnosticDelivery = nil
                        self?.keyEdgeWake = true
                        self?.requestInputTick()
                    }
                    diagnosticDelivery = timer
                    RunLoop.current.add(timer, forMode: .common)
                }
            }
        }
        if type == .keyDown, recipient > 0, origin != .bridgeOutput,
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
           (key == 8 && (flags == .control || flags == .command) || key == 114 && flags == .control) {
            actions.observeNativeCopy()
        }
        let localDelivery = DestinationSemanticPolicy.acceptsDelivery(
            target: recipient,
            foreground: configuration.context.processID)
        // HID's default profile transports raw keys. This second stage runs only after
        // WindowServer identifies a recipient on this Mac. Never infer it from source focus.
        let destinationPhysical = !evidence.ownEvent &&
            configuration.acceptsDestinationHID && evidence.isSystemHID
        let physical = origin == .physicalFallback || destinationPhysical
        let incoming: Bool
        switch origin { case .remote, .universalControl: incoming = true; default: incoming = false }
        guard physical || incoming else {
            return Unmanaged.passUnretained(event)
        }
        traceResult = "recipient-filter"
        let oldPhysicalCheck = processor.nextPhysicalCheck
        let oldModifierDeadline = heldModifierDeadline
        // Keep release, remote expiry and neutral transitions immediate. Ordinary
        // local counters can wait until the next sampled edge or explicit pull.
        defer {
            let now = ProcessInfo.processInfo.systemUptime
            if incoming || releaseCount > 0 || processor.isAwaitingNeutral != status.awaitingNeutral ||
                oldPhysicalCheck != processor.nextPhysicalCheck || oldModifierDeadline != heldModifierDeadline ||
                ((configuration.nativeMappingAwaitingNeutral || processor.isAwaitingNeutral) &&
                 type == .flagsChanged && HardwareModifierGate.keys.contains(key)) ||
                now - lastCounterTick >= (configuration.diagnostics ? 0.1 : 0.25) ||
                now - lastAuthorizationCheck >= Self.keyEdgeAuthorizationInterval {
                keyEdgeWake = true
                requestInputTick()
            }
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let side = Self.side(key)
        // flagsChanged describes state, not a toggle. UC's virtual HID services
        // can emit the same modifier-down more than once.
        let independentRemoteFlags: Bool
        if case .remote(let index) = origin {
            independentRemoteFlags = configuration.inputRouting.producers[index].independentFlags
        } else { independentRemoteFlags = origin == .universalControl }
        let down = physical || independentRemoteFlags ? side.map { Self.modifierDown($0, flags: event.flags) } : nil
        let phase: KeyPhase = type == .keyDown ? .down : type == .keyUp ? .up : .flagsChanged
        // Modifier edges and owned ups still reconcile state across missing recipients.
        // A new shortcut requires a known local recipient; only an existing native switcher
        // can accept another Tab while WindowServer has temporarily no App recipient.
        let remoteNow = incoming ? ProcessInfo.processInfo.systemUptime : 0
        if phase == .down {
            let nativeTabHeld = recipient == 0 && key == 48 &&
                (physical ? appSwitch.isActive(for: (deliveryContext ?? configuration.context).processID) :
                    remote.hasNativeAppSwitchSession(evidence, now: remoteNow))
            guard DestinationSemanticPolicy.acceptsKeyDown(target: recipient,
                foreground: configuration.context.processID, key: key, nativeTabHeld: nativeTabHeld) else {
                return Unmanaged.passUnretained(event)
            }
        }
        if recipient > 0 {
            let resolved = DestinationSemanticPolicy.context(target: recipient,
                foreground: configuration.context, recipients: configuration.recipients)
            // Unknown modifier recipients still reconcile physical state. A new
            // key-down cannot borrow the foreground App's rules.
            if phase == .down && resolved == nil { return Unmanaged.passUnretained(event) }
            if resolved?.clipboardOnly == true || (recipient != configuration.context.processID && phase == .down &&
                event.getIntegerValueField(.keyboardEventAutorepeat) == 0) {
                requestRecipient(recipient, keyboard: true)
            }
            if let context = resolved,
               context != (deliveryContext ?? configuration.context) {
                // Reconfiguring the router below retires its old outputs and
                // actions. Do not first invalidate its held Control history.
                queueReleases(invalidateRemote: false, invalidateMouse: false)
                deliveryContext = context
                configureProcessor(preservingModifiersOnAppChange: true)
            }
        }
        var normalized = KeyboardEvent(phase, keyCode: key, modifiers: flags,
                                       isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                       modifierSide: side, modifierDown: down)
        normalized.timestamp = event.timestamp
        normalized.allowsTranslation = policyReadable
        if trace { tracePolicy = normalized.allowsTranslation }
        let cutTicket = actions.currentCutTicket
        normalized.finderMovePending = cutTicket != 0
        if calibrationInbox.observe(processID: evidence.processID, key: key, phase: phase, flags: flags, repeatKey: normalized.isRepeat) {
            notifyActivity()
        }
        traceResult = "processor"
        // Retire a missing up before returning a fresh down for the same
        // recipient. Never emit cleanup into another process after a switch.
        func retire(_ key: UInt16, _ flags: Modifiers, _ pid: Int32) {
            // A remote app switch may expire just before its timer fires.
            // Match deliverReleases(): only its latched Command side belongs
            // to the native session, never a keyUp in the receiving app.
            if key == 54 || key == 55 {
                guard let event = NativeSessionEmitter.prepare(type: .flagsChanged, keyCode: key,
                                                               modifiers: flags, marker: marker) else {
                    status.suppressedReleases &+= 1; return
                }
                event.post(tap: .cgSessionEventTap)
                return
            }
            guard pid > 0, pid == recipient,
                  let up = NativeSessionEmitter.prepare(type: .keyUp, keyCode: key, modifiers: flags, marker: marker) else {
                status.suppressedReleases &+= 1; return
            }
            up.postToPid(pid)
        }
        var routed = physical ? RoutedInputDecision(destinationPhysical ?
            processor.processIndependentSource(normalized, retire: retire) : processor.process(normalized, retire: retire)) :
            remote.process(normalized, evidence: evidence, now: remoteNow, retire: retire)
        if physical {
            routed.decision = appSwitch.apply(routed.decision, event: normalized, state: processor.modifiers,
                                             target: (deliveryContext ?? configuration.context).processID)
            if configuration.physicalBackend == .eventTap, phase == .flagsChanged, side != nil {
                heldModifierDeadline = flags.isEmpty ? nil :
                    ProcessInfo.processInfo.systemUptime + KeyboardEventProcessor.physicalReleaseDelay
            }
        }
        var decision = routed.decision
        if phase == .down, configuration.finderEnabled, configuration.context.bundleID == "com.apple.finder",
           [UInt16(48), 115, 116, 119, 121, 123, 124, 125, 126, 17, 13, 0].contains(key) {
            actions.observeFinderNavigation()
        }
        if case .action(let action, let ruleID) = decision {
            if localDelivery && policyReadable && actionAuthority.isCurrent &&
                actions.submit(action, context: configuration.context, source: routed.validity,
                               authority: actionAuthority, expectedCut: cutTicket, ruleID: ruleID) {
                if trace { traceResult = "queued:\(ruleID)" }
                decision = .suppress
            } else if action == .finder(.paste) && normalized.finderMovePending {
                actions.noteRejectedAction()
                decision = .suppress
            } else if action == .finder(.cut) {
                actions.observeNativeCopy(); actions.noteRejectedAction()
                if physical { processor.rejectAction(keyCode: key) }
                else { remote.rejectAction(keyCode: key, evidence: evidence) }
                decision = .passThrough
            } else if routed.validity?.isCurrent != false,
                      let fallback = physical ? processor.fallbackForRejectedClipboardAction(keyCode: key) :
                        remote.fallbackForRejectedClipboardAction(keyCode: key, evidence: evidence) {
                actions.observeNativeCopy()
                decision = fallback
            } else {
                actions.noteRejectedAction()
                if case .textNavigation = action, key == 125 || key == 126 {
                    // Never leak a rejected Ctrl+Up into Mission Control.
                    decision = .suppress
                } else {
                    if physical { processor.rejectAction(keyCode: key) }
                    else { remote.rejectAction(keyCode: key, evidence: evidence) }
                    decision = .passThrough
                }
            }
        }
        var result: Unmanaged<CGEvent>? = Unmanaged.passUnretained(event)
        switch decision {
        case .passThrough: traceResult = "pass"
        case .suppress:
            if traceResult == "processor" { traceResult = "suppress" }
            result = nil
        case .emergencyPause:
            traceResult = "emergency-pause"
            queueReleases(); requestInputTick()
            status.emergencyPaused = true
            configureProcessor()
            result = nil
        case .togglePassThrough:
            traceResult = "manual-pass-through"
            queueReleases(); requestInputTick()
            status.manualPassThrough = processor.manualPassThrough
            configureProcessor()
            result = nil
        case .action: traceResult = "action" // Resolved above, including the paired clipboard fallback.
        case let .rewrite(outputKey, outputModifiers, ruleID):
            if trace { traceResult = "rewrite:\(ruleID)" }
            if NativeSessionEmitter.requiresSessionRouting(ruleID) {
                // Synchronous input delivery: no detached work, queue or timer. Policy
                // and source validity are checked at the point of native dispatch.
                if configuration.enabled && configuration.hostAllowsTranslation && !status.emergencyPaused && status.fault == nil &&
                    !processor.manualPassThrough && routed.validity?.isCurrent != false &&
                    !status.secureInput,
                   let output = NativeSessionEmitter.prepare(type: type, keyCode: outputKey, modifiers: outputModifiers, marker: marker) {
                    output.post(tap: .cgSessionEventTap); result = nil
                }
            } else {
                if let output = EventRewriter.keyboardReplacement(for: event, keyCode: outputKey, modifiers: outputModifiers, marker: marker) {
                    // Quartz owns and releases a replacement returned by the
                    // tap. Transfer one retain; ARC keeps no per-key history.
                    result = Unmanaged.passRetained(output)
                } else {
                    EventRewriter.apply(to: event, keyCode: outputKey, modifiers: outputModifiers, marker: marker)
                }
            }
            if phase == .down && !normalized.isRepeat && diagnostics.deadline != nil &&
                diagnostics.isActive(at: ProcessInfo.processInfo.systemUptime) {
                appendDiagnostic(rule: ruleID, application: (deliveryContext ?? configuration.context).bundleID,
                    microseconds: Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
            }
        }
        if physical && phase == .down && configuration.physicalBackend == .eventTap {
            // A submitted action owns the initial down even when its final
            // decision is suppress. Discarded repeats and duplicate downs
            // must not postpone a release check.
            switch routed.decision {
            case .rewrite, .action:
                processor.trackPhysicalShortcut(key: key, now: ProcessInfo.processInfo.systemUptime)
            default: break
            }
        }
        return result
    }

    static func shouldObserveProducer(_ evidence: InputOriginEvidence, origin: InputSourceClass,
                                      routing: InputRoutingSnapshot, isKeyboard: Bool,
                                      recentlyReported: [ProducerReport?], now: @autoclosure () -> Double) -> Bool {
        guard evidence.processID > 0, !evidence.ownEvent else { return false }
        switch origin {
        case .remote:
            // Discovery proves identity, not delivery. Mark the first actual
            // keyboard event, even when a prior scan already found the host.
            return isKeyboard && !routing.observedProducerPIDs.contains(evidence.processID)
        case .unknown:
            // An identity lookup can fail or its bounded queue can be full.
            // Retry on later input. A pointer observation cannot stand in for a key.
            let time = now()
            return !recentlyReported.contains {
                guard let report = $0 else { return false }
                return report.observation.processID == evidence.processID && time - report.time < 2 &&
                    (!isKeyboard || report.observation.isKeyboard)
            }
        default:
            return false
        }
    }

    /// Restrict short-term traces to modifier edges and clipboard chords, never ordinary text.
    static func tracesShortcutInput(type: CGEventType, key: UInt16, flags: Modifiers, isRepeat: Bool) -> Bool {
        if type == .flagsChanged { return key == 59 || key == 62 || key == 63 }
        guard type == .keyDown, !isRepeat,
              !flags.intersection([.control, .command, .fn]).isEmpty else { return false }
        return key == 0 || key == 7 || key == 8 || key == 9
    }
    static func modifierDown(_ side: ModifierSide, flags: CGEventFlags) -> Bool {
        guard modifiers(flags).contains(side.group) else { return false }
        // Native side masks from IOKit's IOLLEvent.h. They distinguish a side's
        // release while its peer remains held, without toggling duplicate downs.
        let masks: (own: UInt64, group: UInt64)
        switch side {
        case .leftControl: masks = (0x1, 0x2001)
        case .rightControl: masks = (0x2000, 0x2001)
        case .leftShift: masks = (0x2, 0x6)
        case .rightShift: masks = (0x4, 0x6)
        case .leftCommand: masks = (0x8, 0x18)
        case .rightCommand: masks = (0x10, 0x18)
        case .leftOption: masks = (0x20, 0x60)
        case .rightOption: masks = (0x40, 0x60)
        }
        if flags.rawValue & masks.group != 0 { return flags.rawValue & masks.own != 0 }
        // Aggregate-only transports cannot identify a release while the peer
        // stays down. Preserve the reported held group until its neutral edge;
        // never invent a release from an identical repeated event.
        return true
    }
    private func appendDiagnostic(rule: String, application: String, microseconds: Double, detail: String? = nil) {
        diagnostics.append(rule: rule, application: application, microseconds: microseconds,
            detail: detail, now: ProcessInfo.processInfo.systemUptime)
    }

    public static func modifiers(_ flags: CGEventFlags) -> Modifiers {
        var value: Modifiers = []
        if flags.contains(.maskControl) { value.insert(.control) }
        if flags.contains(.maskCommand) { value.insert(.command) }
        if flags.contains(.maskAlternate) { value.insert(.option) }
        if flags.contains(.maskShift) { value.insert(.shift) }
        if flags.contains(.maskSecondaryFn) { value.insert(.fn) }
        return value
    }
    public static func replacingModifiers(_ original: CGEventFlags, with value: Modifiers) -> CGEventFlags {
        var flags = original.subtracting([.maskControl, .maskCommand, .maskAlternate, .maskShift, .maskSecondaryFn])
        // Remove device-dependent side bits as well; otherwise raw Ctrl flags leak into Cmd events.
        let sideMask: UInt64 = 0x00000001 | 0x00000002 | 0x00000004 | 0x00000008 |
                              0x00000010 | 0x00000020 | 0x00000040 | 0x00002000
        flags = CGEventFlags(rawValue: flags.rawValue & ~sideMask)
        if value.contains(.control) { flags.insert(.maskControl) }
        if value.contains(.command) { flags.insert(.maskCommand) }
        if value.contains(.option) { flags.insert(.maskAlternate) }
        if value.contains(.shift) { flags.insert(.maskShift) }
        if value.contains(.fn) { flags.insert(.maskSecondaryFn) }
        return flags
    }
    private static func side(_ key: UInt16) -> ModifierSide? {
        switch key {
        case 59: .leftControl
        case 62: .rightControl
        case 55: .leftCommand
        case 54: .rightCommand
        case 58: .leftOption
        case 61: .rightOption
        case 56: .leftShift
        case 60: .rightShift
        default: nil
        }
    }
}
