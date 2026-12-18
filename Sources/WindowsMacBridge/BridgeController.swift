import AppKit
@preconcurrency import ApplicationServices
import SwiftUI
import BridgeCore
import BridgePlatform
import InputSourceSupport
import InputSourceCore
import HIDProtocol
import FinderSync
import Carbon
import IOKit.hid

@MainActor final class BridgeController: ObservableObject {
    @Published var settingsPage = SettingsPage.permissions
    let inputSources = InputSourceCoordinator()
    @Published var sourceStatus = InputSourceStatus()
    @Published var sourceDiagnostics = ""
    @Published var sourceLog = ""
    @Published var status = EngineStatus()
    @Published var context = ApplicationContext()
    @Published var settings: BridgeSettings
    @Published var layoutID = "unknown"
    @Published var layoutSupported = false
    @Published var pauseUntil: Date?
    @Published var pausedUntilRestart = false
    @Published var diagnosticsEnabled = false
    @Published var configurationError: String?
    @Published var recoveryProtectionArmed = false
    @Published var recoveryProtectionIssue: String?
    @Published var presetNotice: String?
    var bundledInstallerAvailable: Bool { BundledBackendInstaller.available }
    var backgroundInstallationNeeded: Bool { settings.usesHID && BundledBackendInstaller.needsInstallation }
    @Published private(set) var driverApprovalNotice: String?
    @Published private(set) var driverApprovalLaunched = false
    private let driverActivation = DriverActivationLauncher()
    private var driverRegistered = false
    private(set) var preparedSetupThisLaunch = false
    func requestDriverActivation() {
        guard settings.usesHID else { return }
        if driverVerification != .granted { prepareDriverActivation() }
        openDriverSettings()
    }
    private func prepareDriverActivation() {
        guard settings.usesHID, !driverApprovalLaunched, !backgroundInstallationNeeded else { return }
        driverApprovalLaunched = true
        driverVerification = .awaitingVerification
        driverNeedsVerification = true
        do {
            try driverActivation.start { [weak self] result in
                guard let self else { return }
                self.driverApprovalLaunched = false
                if result != 0 { self.driverApprovalNotice = "驅動程式準備尚未完成；請依系統提示核准或重新開機，再開啟 App。" }
                self.refreshDriverPermission()
            }
            driverApprovalNotice = "鍵盤驅動已送出核准要求；請在此項的系統設定核准。"
        } catch {
            driverApprovalLaunched = false
            driverApprovalNotice = error.localizedDescription
        }
    }
    @Published var targetApp: ApplicationContext?
    @Published var hidStatus = HIDStatus()
    @Published var screenshotStatus = ScreenshotStatus()
    @Published var macBookKeyboardStatus = MacBookKeyboardMappingStatus()
    @Published var remoteSources: [RemoteSourceStatus] = []
    @Published private(set) var calibrationStatus = RemoteCalibrationStatus()
    @Published private(set) var remotePreferenceNotice: String?
    @Published private(set) var permissionChecklist = PermissionChecklistState()
    var permissions: PermissionSnapshot { permissionChecklist.verified }
    var keyboardPermissionRestartSuggested: Bool {
        permissions.keyboardControlPartiallyGranted &&
        !permissionChecklist.awaitingVerification.contains(.accessibility) &&
        !permissionChecklist.awaitingVerification.contains(.posting) &&
        !CommandLine.arguments.contains("--permission-relaunch")
    }
    @Published private(set) var permissionRelaunchPending = false
    @Published private(set) var permissionRelaunchNotice: String?
    func restartForPermissions() {
        guard !permissionRelaunchPending else { return }
        do {
            try PermissionRelauncher.start()
            permissionRelaunchPending = true
            // The existing termination handler stops capture, invalidates old
            // screenshot work and restores this App's keyboard mapping.
            NSApp.terminate(nil)
        } catch { permissionRelaunchNotice = error.localizedDescription }
    }
    var inputMonitoringVerification: PermissionVerification {
        let main = permissionChecklist.verification(for: [.listening])
        guard main == .granted, settings.usesHID else { return main }
        return hid?.hasFreshVerifiedStatus == true ? PermissionVerification(verifiedGrant: hid?.status.permissions) : backgroundInputVerification
    }
    @Published private(set) var backgroundInputVerification = PermissionVerification.unchecked
    @Published private(set) var backgroundInputNotice: String?
    private var backgroundInputCheckPending = false
    @Published private(set) var driverVerification = PermissionVerification.unchecked
    private var driverCheckTask: Task<Void, Never>?
    private var driverNeedsVerification = true
    @Published private(set) var permissionsCheckedAt: Date?
    var finderExtensionEnabled: Bool { permissions.finderExtension }
    private let engine = InputEngine()
    private let remoteRegistry = RemoteSourceRegistry()
    private var lastEngineConfiguration: EngineConfiguration?
    private var recipientContexts: [Int32: ApplicationContext] = [:]
    private var recipientOverrides: [String: ApplicationMode] = [:]
    private lazy var calibration = RemoteCalibrationCoordinator(inbox: engine.calibrationInbox)
    /// Active HID client plus any client still retiring its capture lease.
    private let hidSlot = HIDBackendSlot()
    private var hid: HIDBackendClient? { hidSlot.active }
    private let store = SettingsStore()
    let installationRecoveryPending: Bool
    private let screenshot = ScreenshotManager()
    private var screenshotPreview: ScreenshotThumbnailPresenter?
    private let macBookKeyboard = MacBookKeyboardMapper()
    private var registry: ApplicationRegistry?
    private var timer: Timer?
    private var timerPlan: RuntimeWakePlan = .stopped
    private var running = false
    private var terminating = false
    private var observers: [NSObjectProtocol] = []
    private var applicationActivationObserver: NSObjectProtocol?
    private enum SuspensionReason { case systemSleep, screensSleep, inactiveSession }
    private var suspensionReasons = Set<SuspensionReason>()
    private var sessionActive: Bool { suspensionReasons.isEmpty }
    private var restartToken: UInt64 = 0
    private var lastEmergency = false
    private var policy = RuntimePolicyCoordinator()
    private var settingsRevision: UInt64 = 0
    private var sessionEpoch: UInt64 = 0
    private var lastAppliedSettings: BridgeSettings?
    private var transitionApplying = false
    private var transitionRequested = false
    private var debugUntil: Date?
    var onStatusChange: (() -> Void)?

    var hidUsesReceivingTap: Bool {
        settings.usesHID && BackendCapabilities.eventTap.supports(
            settings.effectiveKeyboardScope, preferences: settings.effectiveDeviceInputs)
    }
    private var receivingTapReady: Bool { status.tapActive && status.fault == nil }
    var isOperating: Bool {
        guard !terminating, settings.enabled, !paused, !status.emergencyPaused, permissions.keyboardControlGranted, permissions.listening,
              sessionActive, !status.secureInput, !status.manualPassThrough else { return false }
        if settings.usesHID {
            return hidStatus.permissions && hidStatus.driverReady && hidStatus.capturedDevices > 0 &&
                (!hidUsesReceivingTap || receivingTapReady)
        }
        return status.tapActive && status.fault == nil && status.backendIssue == nil && !status.awaitingNeutral
    }
    var paused: Bool { pausedUntilRestart || (pauseUntil.map { $0 > Date() } ?? false) }
    var summary: String {
        if terminating { return "正在還原鍵盤並結束；請放開所有按鍵" }
        // Reopening the App does not resume recovery; only the explicit install action does.
        if settings.isAdvancedModeEnabled && installationRecoveryPending { return "背景元件更新中斷。請在進階設定執行「安裝進階背景元件」並依復原提示操作。" }
        if let configurationError { return configurationError }
        if !settings.enabled { return "已停用" }
        if paused || status.emergencyPaused { return "已暫停" }
        if hidSlot.releaseUnconfirmed { return "Helper 未確認釋放鍵盤；確認鍵盤正常後按「恢復／重啟引擎」" }
        if hidSlot.releasePending { return "等待 Helper 安全釋放；新後端尚未啟動" }
        if !permissions.keyboardControlGranted { return "等待鍵盤控制授權（\(KeyboardPermissionRequest.settingsTitle)）" }
        if !permissions.listening { return "等待輸入監控授權" }
        if settings.usesHID {
            if macBookKeyboardStatus.restorePending { return "等待 Fn／Ctrl 原生交換還原；HID 尚未啟動" }
            if hidStatus.manualPassThrough { return "右 Option+P 穿透：ON" }
            if hidStatus.capturedDevices == 0 { return hidStatus.state }
            if !context.mode.allowsTranslation { return context.mode.title }
            if hidUsesReceivingTap && !receivingTapReady { return status.fault ?? "HID 已接管；接收端快捷鍵攔截尚未啟用。" }
            return "Windows HID Mode：ON（\(hidStatus.capturedDevices) 個裝置）"
        }
        if status.manualPassThrough { return "右 Option+P 穿透：ON" }
        if let issue = status.backendIssue { return issue }
        if !status.accessibility { return "等待輔助使用權限" }
        if !status.postAccess { return "鍵盤控制授權尚未完成；請重新要求授權" }
        if let fault = status.fault { return fault }
        if !sessionActive { return "Session 暫停" }
        if status.secureInput { return "Secure Input — 原樣通過" }
        if !context.mode.allowsTranslation { return context.mode.title }
        if !layoutSupported { return "基本複製貼上：ON（此輸入來源未啟用延伸規則）" }
        if !status.tapActive { return "Event Tap 尚未啟用" }
        if status.awaitingNeutral { return "請放開所有按鍵" }
        return "Windows Mode：ON"
    }

    init() {
        installationRecoveryPending = FileManager.default.fileExists(atPath: HIDService.root + "/.install-recovery")
        settings = store.settings
        refreshPermissions()
        configurationError = store.errorMessage
        do { registry = try ApplicationRegistry() }
        catch { configurationError = "App 保護清單無法載入；翻譯已停用。" }
    }
    func start() {
        guard !running else { return }
        running = true
        macBookKeyboard.onChange = { [weak self] status in
            guard let self else { return }
            let wasPending = macBookKeyboardStatus.restorePending
            let wasAwaiting = macBookKeyboardStatus.awaitingNeutral
            macBookKeyboardStatus = status
            updateRuntimeTimer()
            if wasPending != status.restorePending || wasAwaiting != status.awaitingNeutral { publish() }
        }
        macBookKeyboard.onDiagnostic = { KeyboardMappingDiagnostics.append($0) }
        inputSources.onChange = { [weak self] status in
            guard let self, running else { return }
            let loginChanged = sourceStatus.loginStatus != status.loginStatus
            if sourceStatus != status { sourceStatus = status }
            if loginChanged { refreshPermissions() }
            refreshLayout()
            onStatusChange?()
        }
        inputSources.liveSelectionAllowed = { [weak self] in
            guard let self else { return false }
            return sourceSuspension(for: currentApplicationContext()) == nil
        }
        refreshRecipientContexts()
        refreshApplication()
        let center = NSWorkspace.shared.notificationCenter
        observe(center, NSWorkspace.didActivateApplicationNotification) { $0.refreshApplication() }
        applicationActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.refreshPermissions()
            }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                MainActor.assumeIsolated {
                    guard let self, self.running, pid > 0 else { return }
                    // Resolve the current occupant, never trust an old termination for a reused PID.
                    if let live = NSRunningApplication(processIdentifier: pid), !live.isTerminated {
                        self.recipientContexts[pid] = self.applicationContext(live)
                        self.remoteRegistry.applicationLaunched(pid, path: live.executableURL?.path)
                    } else { self.recipientContexts.removeValue(forKey: pid) }
                    if self.context.processID == pid { self.refreshApplication() }
                    else { self.publish() }
                }
            })
        }
        observe(center, NSWorkspace.willSleepNotification) { $0.setSuspended(.systemSleep, true) }
        observe(center, NSWorkspace.didWakeNotification) { $0.setSuspended(.systemSleep, false) }
        observe(center, NSWorkspace.screensDidSleepNotification) { $0.setSuspended(.screensSleep, true) }
        observe(center, NSWorkspace.screensDidWakeNotification) { $0.setSuspended(.screensSleep, false) }
        observe(center, NSWorkspace.sessionDidResignActiveNotification) { $0.setSuspended(.inactiveSession, true) }
        observe(center, NSWorkspace.sessionDidBecomeActiveNotification) { $0.setSuspended(.inactiveSession, false) }
        inputSources.start()
        screenshot.onChange = { [weak self] status in
            if self?.screenshotStatus != status { self?.screenshotStatus = status }
        }
        screenshot.onPreviewReady = { [weak self] preview in
            guard let self else { return false }
            if self.screenshotPreview == nil { self.screenshotPreview = ScreenshotThumbnailPresenter() }
            return self.screenshotPreview?.present(preview) == true
        }
        screenshot.onDismissPreview = { [weak self] in self?.screenshotPreview?.dismiss() }
        screenshot.start(enabled: false)
        engine.setScreenshotHandler { [weak self] kind, source in self?.screenshot.requestCapture(kind, source: source) }
        remoteRegistry.onChange = { [weak self] in
            guard let self else { return }
            if self.remoteSources != self.remoteRegistry.statuses { self.remoteSources = self.remoteRegistry.statuses }
            self.publish()
        }
        observe(center, NSWorkspace.didTerminateApplicationNotification) { $0.remoteRegistry.maintain([]) }
        refreshPermissions()
        engine.setActivityHandler { [weak self] in self?.tick(inputActivity: true) }
        hidSlot.onOwnershipChange = { [weak self] in self?.tick() }
        engine.start()
        publish()
        updateRuntimeTimer()
    }
    private func updateRuntimeTimer() {
        guard running, let snapshot = policy.current else { return }
        // Calibration expiry is uptime-based; convert it so one one-shot timer covers all deadlines.
        let calibrationExpiry = calibration.status.deadline.map {
            ((Date().timeIntervalSince1970 + max(0, $0 - ProcessInfo.processInfo.systemUptime)) * 100).rounded(.up) / 100
        }
        let deadline = ([pauseUntil, debugUntil].compactMap { $0?.timeIntervalSince1970 } + [calibrationExpiry].compactMap { $0 }).min()
        let plan = RuntimeWakePlan.make(input: snapshot.input,
                                        awaitingMappingNeutral: macBookKeyboardStatus.awaitingNeutral,
                                        deadline: deadline)
        guard plan != timerPlan || (timer == nil && plan != .stopped) else { return }
        timer?.invalidate(); timer = nil; timerPlan = plan
        let interval: Double
        switch plan {
        case .stopped: return
        case .deadline(let time): interval = max(0.01, time - Date().timeIntervalSince1970)
        }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.timer = nil; self.timerPlan = .stopped
                self.tick(); self.updateRuntimeTimer()
            }
        }
        timer?.tolerance = 0.01
    }
    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping @MainActor (BridgeController) -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.running { action(self) } }
        })
    }
    func prepareForTermination() {
        terminating = true
        publish()
    }
    func restoreNativeMappingForTermination() async -> Bool {
        let restored = await macBookKeyboard.restoreForTermination()
        macBookKeyboardStatus = macBookKeyboard.status
        return restored
    }
    func cancelTermination() {
        terminating = false
        publish()
    }
    func stop() {
        running = false
        driverActivation.stop()
        driverCheckTask?.cancel(); driverCheckTask = nil
        remoteRegistry.configure(active: false, preferences: settings.remoteSources)
        remoteRegistry.onChange = nil
        calibration.cancel()
        timer?.invalidate(); timer = nil; timerPlan = .stopped
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        if let observer = applicationActivationObserver { NotificationCenter.default.removeObserver(observer) }
        applicationActivationObserver = nil
        screenshot.stop()
        // Restoring a pending lease during quit must not re-enable the HID backend.
        macBookKeyboard.onChange = nil
        macBookKeyboard.stop()
        engine.observeActiveWindow(processID: 0)
        engine.stop()
        hidSlot.onOwnershipChange = nil
        hidSlot.stopAll()
        inputSources.stop()
    }
    /// Engine counters are pulled on demand; key edges no longer wake the host.
    func refreshEngineStatus() { tick() }
    private func tick(inputActivity: Bool = false) {
        if !inputActivity { engine.maintain() }
        let observations = engine.producerInbox.takeObservations()
        if !inputActivity || !observations.isEmpty { remoteRegistry.maintain(observations: observations) }
        var recipientsChanged = false
        for pid in engine.recipientInbox.take() {
            if let app = NSRunningApplication(processIdentifier: pid),
               let value = applicationContext(app), value.processID == pid {
                if recipientContexts[pid] != value { recipientContexts[pid] = value; recipientsChanged = true }
            } else {
                if recipientContexts.removeValue(forKey: pid) != nil { recipientsChanged = true }
            }
        }
        if !inputActivity || !observations.isEmpty { screenshot.applyInputRouting(remoteRegistry.snapshot) }
        // Reuse the existing lifecycle tick only while a mapping mutation is waiting.
        if macBookKeyboardStatus.awaitingNeutral { refreshMacBookKeyboard() }
        let previousStatus = status
        let previousAccessibility = status.accessibility
        let previousPosting = status.postAccess
        let previousListening = status.listenAccess
        var next = engine.snapshot()
        if settings.usesHID {
            if let hid, hidStatus != hid.status { hidStatus = hid.status }
            next.manualPassThrough = hidStatus.manualPassThrough
            next.emergencyPaused = hidStatus.emergencyPaused
            next.secureInput = hidStatus.secureInput
            next.processed &+= hidStatus.processed; next.translated &+= hidStatus.translated
            next.maxMicroseconds = max(next.maxMicroseconds, hidStatus.maxMicroseconds)
        }
        // Publishing identical snapshots wakes SwiftUI even when no window is visible.
        let changed = status != next
        if changed { status = next }
        // A cached engine snapshot is not proof of authorization. A transition
        // triggers a native recheck, never an optimistic green checkmark.
        if permissionChecklist.awaitingVerification.isEmpty &&
            (previousAccessibility != next.accessibility || previousPosting != next.postAccess ||
             previousListening != next.listenAccess) {
            refreshPermissions()
        }
        if (previousAccessibility != next.accessibility || previousListening != next.listenAccess || previousPosting != next.postAccess) &&
            settings.screenshotAutoCopy {
            screenshot.verifyAndRepair(reason: "鍵盤控制／輸入監控權限變更")
        }
        if let until = pauseUntil, until <= Date() { resume() }
        if let until = debugUntil, until <= Date() { setDiagnostics(false) }
        if status.emergencyPaused && !lastEmergency {
            pausedUntilRestart = true; pauseUntil = nil; publish()
        }
        lastEmergency = status.emergencyPaused
        if !inputActivity || recipientsChanged || previousStatus.manualPassThrough != next.manualPassThrough ||
            previousStatus.secureInput != next.secureInput || previousStatus.emergencyPaused != next.emergencyPaused ||
            previousAccessibility != next.accessibility || previousPosting != next.postAccess || previousListening != next.listenAccess {
            publish()
        }
        if changed { onStatusChange?() }
    }
    private func refreshLayout() {
        let current = KeyboardLayoutResolver.current(allowIME: settings.allowIMEShortcuts)
        let supported = current.supported && !sourceStatus.selectionInProgress
        if layoutID != current.id || layoutSupported != supported {
            layoutID = current.id; layoutSupported = supported; publish()
        }
    }
    private func currentApplicationContext() -> ApplicationContext {
        guard let app = NSWorkspace.shared.frontmostApplication else { return ApplicationContext() }
        return applicationContext(app) ?? ApplicationContext()
    }
    private func applicationContext(_ app: NSRunningApplication) -> ApplicationContext? {
        RunningApplicationSnapshot.context(for: app, registry: registry, overrides: settings.overrides)
    }
    private func refreshRecipientContexts() {
        recipientContexts = RunningApplicationSnapshot.contexts(for: NSWorkspace.shared.runningApplications,
                                                               registry: registry, overrides: settings.overrides)
        recipientOverrides = settings.overrides
    }
    private func refreshApplication() {
        context = currentApplicationContext()
        if context.processID > 0 { recipientContexts[context.processID] = context }
        if context.processID == ProcessInfo.processInfo.processIdentifier { refreshPermissions() }
        if macBookKeyboardStatus.awaitingNeutral { refreshMacBookKeyboard() }
        if context.processID != ProcessInfo.processInfo.processIdentifier { targetApp = context }
        refreshLayout()
        publish()
    }
    func refreshPermissions(userInitiated: Bool = false, recheckScreenshotFolder: Bool = false) {
        // A source/login notification in the background must not confirm a
        // settings link. Verify once the user returns, or explicitly rechecks.
        if !userInitiated && !permissionChecklist.awaitingVerification.isEmpty && !NSApp.isActive { return }
        let previous = permissionChecklist.verified
        let current = PermissionStatus.current(advanced: settings.usesHID)
        var next = permissionChecklist
        next.verify(current)
        if permissionChecklist != next { permissionChecklist = next }
        permissionsCheckedAt = Date()
        if settings.usesHID && (userInitiated || driverNeedsVerification || (NSApp.isActive && settingsPage == .permissions)) {
            refreshDriverPermission()
            if !backgroundInstallationNeeded { refreshBackgroundInputPermission() }
        }
        if running && previous != current {
            publish()
            engine.maintain()
            if settings.screenshotAutoCopy {
                screenshot.verifyAndRepair(reason: "授權狀態重新確認")
            }
        }
    }
    private func refreshDriverPermission() {
        guard settings.usesHID else { return }
        guard driverCheckTask == nil else { driverNeedsVerification = true; return }
        driverNeedsVerification = false
        driverVerification = .awaitingVerification
        driverCheckTask = Task { [weak self] in
            let result = await DriverPermissionCheck.read()
            guard !Task.isCancelled, let self else { return }
            self.driverCheckTask = nil
            guard self.settings.usesHID else { return }
            if self.driverNeedsVerification { self.refreshDriverPermission() }
            else {
                self.driverVerification = PermissionVerification(verifiedGrant: result?.granted)
                self.driverRegistered = result?.registered ?? false
                if result?.granted == true { self.driverApprovalNotice = nil }
            }
        }
    }
    private func openDriverSettings() {
        driverVerification = .awaitingVerification
        driverNeedsVerification = true
        if #available(macOS 15, *), let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.driver_extension.extension-point"),
           NSWorkspace.shared.open(url) { return }
        inputSources.openLoginSettings()
    }
    func openPermissionSettings(_ kind: PermissionKind) {
        var next = permissionChecklist
        next.beginNavigation(to: kind)
        permissionChecklist = next
        // These links only navigate. Request APIs and login registration belong
        // to explicit feature controls, and their return values are not grants.
        switch kind {
        case .accessibility, .posting: openPermissions()
        case .listening: openInputMonitoring()
        case .screenRecording: openScreenRecording()
        case .finderExtension: openFinderExtensionSettings()
        case .loginItem: inputSources.openLoginSettings()
        }
    }
    func requestLoginItem() {
        inputSources.setLoginEnabled(true)
        refreshPermissions(userInitiated: true)
        openPermissionSettings(.loginItem)
    }
    private func sourceSuspension(for app: ApplicationContext) -> InputSourceSuspension? {
        if settings.isAdvancedModeEnabled && installationRecoveryPending { return .protectedApplication }
        if IsSecureEventInputEnabled() { return .protectedApplication }
        return InputSourcePolicy.suspension(context: app,
            isHostApp: app.processID == ProcessInfo.processInfo.processIdentifier,
            paused: terminating || paused || status.emergencyPaused || status.manualPassThrough, sessionActive: sessionActive)
    }
    private func setSuspended(_ reason: SuspensionReason, _ suspended: Bool) {
        if suspended { suspensionReasons.insert(reason) } else { suspensionReasons.remove(reason) }
        sessionEpoch &+= 1
        if !suspended && sessionActive {
            refreshMacBookKeyboard()
            refreshRecipientContexts()
            refreshApplication()
        }
        if !suspended && settings.screenshotAutoCopy {
            screenshot.verifyAndRepair(reason: "Session 恢復")
        }
        publish()
        if !suspended && sessionActive {
            // A background Screen Sharing agent need not emit an NSWorkspace
            // application-launch notification. Scan once on session resume,
            // after publish() has reactivated the source registry.
            remoteRegistry.discover()
        }
    }
    private var lastMappingPolicy: (enabled: Bool, native: Bool, active: Bool, restart: UInt64)?
    private func configureMacBookKeyboard(configuration: EngineConfiguration) {
        let native = configuration.usesNativePhysicalMapping
        let enabled = settings.macBookFnControlSwap && policy.current?.permitsPhysicalNormalization == true
        if let old = lastMappingPolicy, old == (enabled, native, sessionActive, restartToken),
           macBookKeyboardStatus.issue == nil, !macBookKeyboardStatus.restorePending,
           !macBookKeyboardStatus.awaitingNeutral { return }
        lastMappingPolicy = (enabled, native, sessionActive, restartToken)
        macBookKeyboard.configure(enabled: enabled,
            eventTapBackend: native, sessionActive: sessionActive)
        macBookKeyboardStatus = macBookKeyboard.status
    }
    func setMacBookFnControlSwap(_ value: Bool) {
        let wasUsingHID = settings.usesHID
        store.setMacBookKeyboardMode(value); settings = store.settings
        configurationError = store.errorMessage
        guard store.errorMessage == nil else { return }
        if value {
            closeAdvancedMode()
            if wasUsingHID { restartToken &+= 1 }
        }
        publish()
    }
    func refreshMacBookKeyboard() {
        macBookKeyboard.refresh()
        macBookKeyboardStatus = macBookKeyboard.status
    }
    func setScreenshotAutoCopy(_ value: Bool) {
        store.update { $0.screenshotAutoCopy = value }
        settings = store.settings
        configurationError = store.errorMessage
        guard store.errorMessage == nil else { return }
        publish()
    }
    func setWinRunEnabled(_ value: Bool) {
        store.update { $0.winRunEnabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func setWinSettingsEnabled(_ value: Bool) {
        store.update { $0.winSettingsEnabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func setWinTaskViewEnabled(_ value: Bool) {
        store.update { $0.winTaskViewEnabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    var screenshotLogPath: String { screenshot.logPath }
    func refreshSourceDiagnostics() {
        sourceDiagnostics = inputSources.diagnostics
        let generation = policy.current?.generation
        inputSources.readRecentLog { [weak self] text in
            guard let self, self.policy.current?.generation == generation else { return }
            self.sourceLog = text
        }
        sourceStatus = inputSources.status
    }
    func refreshSourceStatistics() {
        sourceStatus = inputSources.status
    }
    private func publish() {
        guard running else { return }
        guard !transitionApplying else { transitionRequested = true; return }
        transitionApplying = true
        defer {
            transitionApplying = false
            if transitionRequested { transitionRequested = false; publish() }
        }
        synchronizeHIDMode()
        if recipientOverrides != settings.overrides { refreshRecipientContexts() }
        if lastAppliedSettings != settings.physicalPolicySettings { settingsRevision &+= 1; lastAppliedSettings = settings.physicalPolicySettings }
        var input = RuntimePolicyInput()
        input.backend = settings.effectiveInputBackend; input.deviceScope = settings.effectiveKeyboardScope
        input.foreground = context
        input.paused = terminating || paused || status.emergencyPaused
        input.manualPassThrough = status.manualPassThrough
        input.secureInput = IsSecureEventInputEnabled()
        input.session = sessionEpoch; input.sessionActive = sessionActive
        input.shortcutEnabled = settings.enabled && registry != nil && configurationError == nil && (!settings.isAdvancedModeEnabled || !installationRecoveryPending)
        input.screenshotEnabled = settings.screenshotAutoCopy
        input.settingsRevision = settingsRevision
        input.restartToken = restartToken
        input.accessibility = AXIsProcessTrusted(); input.posting = CGPreflightPostEventAccess()
        input.listening = CGPreflightListenEventAccess()
        input.loginItemEnabled = permissions.loginItem
        input.layoutIdentity = layoutID
        input.layoutSupported = layoutSupported; input.diagnosticsEnabled = diagnosticsEnabled
        // Any client still retiring a lease gates BOTH backends until its bounded stop resolves.
        input.hidReleasePending = hidSlot.releasePending
        input.nativeRestorePending = macBookKeyboardStatus.restorePending || macBookKeyboardStatus.awaitingNeutral
        let previous = policy.current
        let snapshot = policy.transition(input)
        let observesWindow = snapshot.permitsShortcuts && settings.altF4Enabled && context.mode.allowsTranslation
        engine.observeActiveWindow(processID: observesWindow ? context.processID : 0)
        remoteRegistry.configure(active: snapshot.permitsShortcuts, preferences: settings.remoteSources)
        calibration.refresh(policy: snapshot, producers: remoteRegistry.snapshot.producers)
        synchronizeCalibrationStatus()
        updateRuntimeTimer()
        if previous == snapshot {
            guard var config = lastEngineConfiguration else { return }
            let deviceChanged = config.deviceInputs != settings.effectiveDeviceInputs
            let routingChanged = config.inputRouting != remoteRegistry.snapshot
            let recipientsChanged = config.recipients != recipientContexts
            // restorePending can mask an awaitingNeutral flip in the policy input.
            // The engine needs the exact flag: it decides whether key edges wake us.
            let neutralChanged = config.nativeMappingAwaitingNeutral != macBookKeyboardStatus.awaitingNeutral
            guard deviceChanged || routingChanged || neutralChanged || recipientsChanged else { return }
            config.recipients = recipientContexts
            config.inputRouting = remoteRegistry.snapshot; config.deviceInputs = settings.effectiveDeviceInputs
            config.nativeMappingAwaitingNeutral = macBookKeyboardStatus.awaitingNeutral
            lastEngineConfiguration = config
            if deviceChanged { hid?.update(config, active: settings.usesHID && !macBookKeyboardStatus.restorePending) }
            if deviceChanged || routingChanged {
                screenshot.applyPhysicalPreferences(config.deviceInputs)
                screenshot.applyInputRouting(config.inputRouting)
            }
            engine.update(config)
            return
        }
        var config = EngineConfiguration()
        config.context = context
        config.recipients = recipientContexts
        config.enabled = snapshot.permitsInput
        // Without this the tap is destroyed and Secure Input ending inside the same
        // App was never observed: translation stayed off until the next App switch.
        config.observesSecureInputEnd = snapshot.awaitsSecureInputEnd
        config.generation = snapshot.generation
        config.runtimePolicy = snapshot
        config.physicalBackend = settings.effectiveInputBackend
        config.inputRouting = remoteRegistry.snapshot
        config.deviceInputs = settings.effectiveDeviceInputs
        config.sessionActive = sessionActive
        config.layoutSupported = layoutSupported
        config.diagnostics = diagnosticsEnabled
        config.restartToken = restartToken
        config.keyboardScope = settings.effectiveKeyboardScope
        config.finderEnabled = settings.finderEnabled
        config.finderPermanentDeleteEnabled = settings.finderPermanentDeleteEnabled
        config.textNavigationEnabled = settings.textNavigationEnabled
        config.altF4Enabled = settings.altF4Enabled
        config.windowsKeyModifier = settings.windowsKeyModifier
        config.macBookFnControlSwap = settings.macBookFnControlSwap
        config.winRunEnabled = settings.winRunEnabled
        config.winSettingsEnabled = settings.winSettingsEnabled
        config.winTaskViewEnabled = settings.winTaskViewEnabled
        config.finderBrightnessEnterEnabled = settings.finderBrightnessEnterEnabled
        // The rule engine checks the receiving App mode. Keep the feature flag
        // stable across App-only changes; ScreenshotManager still applies the
        // stricter runtime policy and cancels old jobs on every generation.
        config.screenshotEnabled = input.screenshotEnabled && snapshot.permitsShortcuts
        config.printScreenBehavior = settings.printScreenBehavior
        // Disable old ownership before native mapping restoration or new capture begins.
        var stopped = config; stopped.enabled = false
        if lastEngineConfiguration.map({ config.preservesModifiers(from: $0) }) != true {
            engine.update(stopped)
        }
        if previous?.input.backend != snapshot.input.backend { hid?.update(stopped, active: false) }
        configureMacBookKeyboard(configuration: config)
        config.nativeMappingAwaitingNeutral = macBookKeyboardStatus.awaitingNeutral
        screenshot.applyRuntimePolicy(snapshot, windowsKey: settings.windowsKeyModifier,
                                      printScreen: settings.printScreenBehavior)
        screenshot.applyInputRouting(config.inputRouting)
        screenshot.applyPhysicalPreferences(config.deviceInputs)
        hid?.update(config, active: settings.usesHID && !macBookKeyboardStatus.restorePending)
        // HID transports App-sensitive chords raw; annotated delivery supplies
        // receiving-App semantics. Classified remote sources keep separate ledgers.
        lastEngineConfiguration = config
        engine.update(config)
        inputSources.updateRuntimePolicy(snapshot, protection: sourceSuspension(for: context))
    }
    private func synchronizeHIDMode() {
        let wanted = !terminating && settings.usesHID && !backgroundInstallationNeeded
        let retired = !wanted && hidSlot.active != nil
        hidSlot.synchronize(wanted: wanted)
        if retired { hidStatus = HIDStatus() }
    }
    func setAdvancedModeEnabled(_ value: Bool) {
        store.update { $0.isAdvancedModeEnabled = value }
        settings = store.settings; configurationError = store.errorMessage
        guard store.errorMessage == nil else { return }
        if !value { closeAdvancedMode() }
        restartToken &+= 1; publish(); refreshPermissions()
    }
    private func closeAdvancedMode() {
        driverActivation.stop(); driverCheckTask?.cancel(); driverCheckTask = nil
        driverApprovalLaunched = false
        driverNeedsVerification = true; backgroundInputCheckPending = false
        driverVerification = .unchecked; backgroundInputVerification = .unchecked
        driverApprovalNotice = nil; backgroundInputNotice = nil
        diagnosticsEnabled = false; debugUntil = nil
        if settingsPage == .diagnostics { settingsPage = .general }
    }
    func installAdvancedBackend() {
        guard settings.usesHID else { return }
        do { try BundledBackendInstaller.launch() }
        catch { driverApprovalNotice = error.localizedDescription }
    }
    func uninstallAdvancedBackend() {
        guard settings.isAdvancedModeEnabled else { return }
        setInputBackend(.eventTap)
        do {
            try BundledBackendInstaller.uninstall { [weak self] code in
                self?.driverApprovalNotice = code == 0 ? "已移除本 App 背景元件，共用 Driver 保留。" : "移除未完成或已取消；原背景元件保留。"
            }
        } catch { driverApprovalNotice = error.localizedDescription }
    }
    func setLoginEnabled(_ value: Bool) {
        inputSources.setLoginEnabled(value); refreshPermissions()
    }
    func setEnabled(_ value: Bool) {
        store.update { $0.enabled = value }; settings = store.settings
        configurationError = store.errorMessage
        if value { resume() } else { publish() }
    }
    func applyRecommendedPreset() {
        store.applyRecommendedPreset()
        settings = store.settings; configurationError = store.errorMessage
        if let error = store.errorMessage { presetNotice = error; publish(); return }
        syncFinderExtensionPreference()
        refreshApplication()
        resume()
        presetNotice = "已套用建議預設並恢復引擎。"
    }
    func setKeyboardScope(_ value: KeyboardScope) {
        store.update { $0.keyboardScope = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func setInputBackend(_ value: InputBackend) {
        guard settings.isAdvancedModeEnabled else { return }
        store.update { $0.inputBackend = value
            $0.keyboardScope = .allKeyboards
        }
        settings = store.settings; configurationError = store.errorMessage
        // Restore native layout before starting HID, which already swaps these physical keys.
        // HID virtual output and uncaptured external keyboards can have different
        // Win modifiers. A session tap cannot identify which device sent S, so
        // do not claim Shift+Alt+S from another keyboard as a screenshot.
        restartToken &+= 1; publish()
    }
    private func refreshBackgroundInputPermission() {
        guard settings.usesHID, let hid, !backgroundInputCheckPending else { return }
        backgroundInputCheckPending = true
        backgroundInputVerification = .awaitingVerification
        hid.checkInputAccess { [weak self] grant in
            guard let self, self.settings.usesHID else { return }
            self.backgroundInputCheckPending = false
            self.backgroundInputVerification = PermissionVerification(verifiedGrant: grant)
            self.backgroundInputNotice = grant == nil ? "背景元件尚未連線，請關閉並重新開啟 App。" : nil
        }
    }
    func openUserGuide() {
        if let url = Bundle.main.url(forResource: "UserGuide", withExtension: "md") {
            NSWorkspace.shared.open(url)
        }
    }
    var previewApplicationIDs: [String] {
        Array(Set((registry.map { Array($0.entries.keys) } ?? []) + Array(settings.overrides.keys) +
            ["com.apple.finder", "com.apple.Terminal", "com.google.Chrome", "com.microsoft.VSCode"] +
            (targetApp.map { [$0.bundleID] } ?? []))).filter { !$0.isEmpty }.sorted()
    }
    func previewContext(bundleID: String, executablePath: String = "", displayName: String? = nil) -> ApplicationContext {
        let names = ["com.apple.finder":"Finder", "com.apple.Terminal":"Terminal", "com.google.Chrome":"Google Chrome",
                     "com.apple.Safari":"Safari", "com.microsoft.VSCode":"Visual Studio Code", "com.openai.codex":"Codex"]
        return .init(processID: 1, bundleID: bundleID, displayName: displayName ?? names[bundleID] ?? bundleID,
            mode: registry?.mode(for: bundleID, executablePath: executablePath, overrides: settings.overrides) ?? .disabled,
            executablePath: executablePath, isBrowser: registry?.isBrowser(bundleID) ?? false)
    }
    func openAcceptanceGuide() {
        if let url = Bundle.main.url(forResource: "AcceptanceGuide", withExtension: "md") {
            NSWorkspace.shared.open(url)
        }
    }
    func setFinderEnabled(_ value: Bool) {
        store.update { $0.finderEnabled = value }; settings = store.settings
        if store.errorMessage == nil { syncFinderExtensionPreference() }
        configurationError = store.errorMessage; publish()
    }
    private func syncFinderExtensionPreference() {
        publish()
    }
    func setPrintScreenBehavior(_ value: PrintScreenBehavior) {
        store.update { $0.printScreenBehavior = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    @discardableResult private func saveRemotePreference(_ preference: RemoteSourcePreference, publishChanges: Bool = true) -> Bool {
        guard settings.remoteSources.contains(where: { $0.identity == preference.identity }) || settings.remoteSources.count < 32 else {
            remotePreferenceNotice = "已達 32 個來源設定上限；請將不使用的來源恢復自動判定後再試。"
            return false
        }
        store.update {
            if let i = $0.remoteSources.firstIndex(where: { $0.identity == preference.identity }) { $0.remoteSources[i] = preference }
            else { $0.remoteSources.append(preference) }
        }
        settings = store.settings; remotePreferenceNotice = store.errorMessage
        if store.errorMessage == nil { configurationError = nil }
        if publishChanges { publish() }
        return store.errorMessage == nil && settings.remoteSources.contains(preference)
    }
    func setRemoteSemantics(_ semantics: RemoteSemantics, source: RemoteSourceStatus) {
        calibration.cancel(); synchronizeCalibrationStatus()
        saveRemotePreference(.init(identity: source.identity, semantics: semantics, transport: source.transport))
    }
    func setRemoteTransport(_ transport: RemoteTransport, source: RemoteSourceStatus) {
        calibration.cancel(); synchronizeCalibrationStatus()
        saveRemotePreference(.init(identity: source.identity, semantics: source.semantics, transport: transport, learned: source.learned))
    }
    func calibrateRemote(_ source: RemoteSourceStatus) {
        publish()
        guard let snapshot = policy.current else { return }
        calibration.begin(source: source, policy: snapshot, producers: remoteRegistry.snapshot.producers,
            previous: settings.remoteSources.first { $0.identity == source.identity })
        synchronizeCalibrationStatus()
        updateRuntimeTimer()
    }
    func cancelRemoteCalibration() {
        calibration.cancel(notice: "已取消校準；原設定保留。")
        synchronizeCalibrationStatus(); updateRuntimeTimer()
    }
    func confirmRemoteCalibration() {
        publish()
        guard let snapshot = policy.current,
              let preference = calibration.proposedPreference(policy: snapshot, producers: remoteRegistry.snapshot.producers) else {
            synchronizeCalibrationStatus(); return
        }
        let saved = saveRemotePreference(preference, publishChanges: false)
        calibration.didSave(preference, success: saved)
        synchronizeCalibrationStatus(); publish()
    }
    func undoRemoteCalibration() {
        guard let undo = calibration.undoProposal(current: settings.remoteSources) else {
            synchronizeCalibrationStatus(); return
        }
        store.update {
            $0.remoteSources.removeAll { $0.identity == undo.identity }
            if let previous = undo.previous { $0.remoteSources.append(previous) }
        }
        settings = store.settings; configurationError = store.errorMessage
        calibration.didUndo(success: store.errorMessage == nil)
        synchronizeCalibrationStatus(); publish()
    }
    func resetRemotePreference(_ source: RemoteSourceStatus) {
        calibration.cancel(); synchronizeCalibrationStatus()
        store.update { $0.remoteSources.removeAll { $0.identity == source.identity } }
        settings = store.settings; configurationError = store.errorMessage; publish()
    }
    func discoverRemoteSources() { remoteRegistry.discover() }
    var canCalibrateRemote: Bool { policy.current?.permitsShortcuts == true }
    private func synchronizeCalibrationStatus() {
        if calibrationStatus != calibration.status { calibrationStatus = calibration.status }
    }
    func setDeviceExperience(_ experience: DeviceExperience, identity: String) {
        guard (settings.deviceInputs.first { $0.identity == identity }?.experience ?? .windows) != experience else { return }
        store.update {
            if let i = $0.deviceInputs.firstIndex(where: { $0.identity == identity }) { $0.deviceInputs[i].experience = experience }
            else if $0.deviceInputs.count < 16 { $0.deviceInputs.append(.init(identity: identity, experience: experience)) }
        }
        settings = store.settings; configurationError = store.errorMessage; publish()
    }
    func setFinderBrightnessEnterEnabled(_ value: Bool) {
        store.update { $0.finderBrightnessEnterEnabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func openFinderExtensionSettings() { FIFinderSyncController.showExtensionManagementInterface() }
    func setFinderPermanentDeleteEnabled(_ value: Bool) {
        store.update { $0.finderPermanentDeleteEnabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func setTextNavigationEnabled(_ value: Bool) {
        store.update { $0.textNavigationEnabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func setAltF4Enabled(_ value: Bool) {
        store.update { $0.altF4Enabled = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func openScreenRecording() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    var canCaptureScreenshotText: Bool { ProductFeatures.screenshotTextRecognition && policy.current?.permitsScreenshots == true && !screenshotStatus.isBusy }
    func captureScreenshotText() {
        guard canCaptureScreenshotText else { return }
        screenshot.requestTextCapture()
    }
    func cancelScreenshot() { screenshot.cancelCapture() }
    func requestScreenRecording() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        refreshPermissions(userInitiated: true)
    }
    func openInputMonitoring() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
    func setIMEShortcuts(_ value: Bool) {
        store.update { $0.allowIMEShortcuts = value }; settings = store.settings
        configurationError = store.errorMessage; refreshLayout(); publish()
    }
    func pause(minutes: Int?) {
        pauseUntil = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        pausedUntilRestart = minutes == nil
        publish(); onStatusChange?()
    }
    func resume() {
        // The explicit restart is the user's confirmation after an unacknowledged HID stop.
        hidSlot.clearUnconfirmedRelease()
        engine.observeActiveWindow(processID: 0)
        pauseUntil = nil; pausedUntilRestart = false; status.emergencyPaused = false
        restartToken &+= 1; publish(); onStatusChange?()
    }
    func setDiagnostics(_ enabled: Bool) {
        diagnosticsEnabled = enabled
        debugUntil = enabled ? Date().addingTimeInterval(300) : nil
        publish()
    }
    func assign(_ mode: ApplicationMode, bundleID: String) {
        guard !bundleID.isEmpty else { return }
        store.update { $0.overrides[bundleID] = mode }
        settings = store.settings; configurationError = store.errorMessage
        refreshApplication()
    }
    func removeOverride(_ bundleID: String) {
        store.update { $0.overrides.removeValue(forKey: bundleID) }
        settings = store.settings; refreshApplication()
    }
    func chooseApplication() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "加入 App 規則"
        panel.message = "加入後先使用原樣通過；回到 App 規則頁選擇要套用的 Profile。"
        if panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier {
            assign(.disabled, bundleID: id)
        }
    }
    func requestAccessibility() {
        _ = KeyboardPermissionRequest.perform(read: { PermissionStatus.current(advanced: settings.usesHID) })
        refreshPermissions(userInitiated: true)
        publish()
    }
    func requestListening() {
        // Exactly one request for this App's Input Monitoring permission.
        if settings.usesHID {
            if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            }
        } else if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        refreshPermissions(userInitiated: true)
    }
    func openPermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
