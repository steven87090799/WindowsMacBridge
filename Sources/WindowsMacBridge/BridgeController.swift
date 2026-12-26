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
    private var foreground = ApplicationContext()
    private var chromePassThrough: ChromeRemotePassThrough? {
        didSet { if oldValue != chromePassThrough { onStatusChange?() } }
    }
    var chromePassThroughActive: Bool { chromePassThrough != nil }
    var canStartChromePassThrough: Bool {
        policy.current?.permitsShortcuts == true &&
            ChromeRemotePassThrough(foreground: foreground, uptime: ProcessInfo.processInfo.systemUptime) != nil
    }
    func toggleChromePassThrough() {
        if chromePassThroughActive {
            chromePassThrough = nil
        } else {
            guard canStartChromePassThrough, currentApplicationContext() == foreground else {
                refreshApplication()
                return
            }
            chromePassThrough = ChromeRemotePassThrough(foreground: foreground, uptime: ProcessInfo.processInfo.systemUptime)
        }
        refreshApplication()
    }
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
    var distributionSupportsSetup: Bool { BundledBackendInstaller.distributionSupportsSetup }
    var backgroundInstallationNeeded: Bool {
        settings.usesHID && (installationRecoveryPending || removalRecoveryPending || BundledBackendInstaller.needsInstallation)
    }
    @Published private(set) var removalRecoveryPending = false
    @Published private(set) var driverApprovalNotice: String?
    @Published private(set) var removalNotice: String?
    @Published private(set) var removalInProgress = false
    private var awaitingReleaseForRemoval = false
    private var removalOriginalScope: KeyboardScope?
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
    @Published private(set) var devicePreferenceNotice: String?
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
        guard !permissionRelaunchPending, !terminating else { return }
        permissionRelaunchPending = true; permissionRelaunchNotice = nil
        NSApp.terminate(nil)
    }
    func confirmTermination() -> Bool {
        guard permissionRelaunchPending else { return true }
        do { try PermissionRelauncher.start(); permissionRelaunchPending = false; return true }
        catch {
            permissionRelaunchNotice = error.localizedDescription
            cancelTermination()
            return false
        }
    }
    var inputMonitoringVerification: PermissionVerification {
        let main = permissionChecklist.verification(for: [.listening])
        guard main == .granted, settings.usesHID else { return main }
        if backgroundProbeID != nil { return .awaitingVerification }
        if let hid, hid.hasFreshVerifiedStatus, let time = hid.verifiedStatusAt, time > (backgroundVerifiedAt ?? 0) {
            return PermissionVerification(verifiedGrant: hid.status.permissions)
        }
        guard let time = backgroundVerifiedAt, ProcessInfo.processInfo.systemUptime - time < 30 else { return .unchecked }
        return backgroundInputVerification
    }
    @Published private(set) var backgroundInputVerification = PermissionVerification.unchecked
    @Published private(set) var backgroundInputNotice: String?
    private var backgroundProbeID: UUID?
    private var backgroundVerifiedAt: TimeInterval?
    @Published private(set) var driverVerification = PermissionVerification.unchecked
    private var driverCheckTask: Task<Void, Never>?
    private var driverNeedsVerification = true
    @Published private(set) var permissionsCheckedAt: Date?
    var finderExtensionEnabled: Bool { permissions.finderExtension }
    private let engine = InputEngine()
    private let remoteRegistry = RemoteSourceRegistry()
    private var lastEngineConfiguration: EngineConfiguration?
    private var recipientIndex = RecipientContextIndex()
    private var recipientContexts: [Int32: ApplicationContext] { recipientIndex.entries }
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
        guard !terminating, !hidSlot.releasePending, settings.enabled, !paused, !status.emergencyPaused, permissions.keyboardControlGranted, permissions.listening,
              sessionActive, !status.secureInput, !status.manualPassThrough else { return false }
        if settings.usesHID {
            return hidStatus.permissions && hidStatus.driverReady && hidStatus.capturedDevices > 0 &&
                (!hidUsesReceivingTap || receivingTapReady)
        }
        return status.tapActive && status.fault == nil && status.backendIssue == nil && !status.awaitingNeutral &&
            !macBookKeyboardStatus.awaitingNeutral
    }
    var paused: Bool { pausedUntilRestart || (pauseUntil.map { $0 > Date() } ?? false) }
    var summary: String {
        if terminating { return "正在還原鍵盤並結束，請放開修飾鍵" }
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
        if status.modifierWaitTimedOut { return "仍偵測到修飾鍵按下，請放開後重新檢查鍵盤" }
        if macBookKeyboardStatus.awaitingNeutral { return "等待修飾鍵放開，Fn／Ctrl 映射尚未完成" }
        if !context.mode.allowsTranslation { return context.mode.title }
        if !layoutSupported { return "基本複製貼上：ON（此輸入來源未啟用延伸規則）" }
        if !status.tapActive { return "Event Tap 尚未啟用" }
        if status.awaitingNeutral { return "請放開 Fn、Ctrl、Shift、Option 和 Command" }
        return "Windows Mode：ON"
    }

    init() {
        installationRecoveryPending = FileManager.default.fileExists(atPath: HIDService.root + "/.install-recovery")
        settings = store.settings
        removalRecoveryPending = FileManager.default.fileExists(atPath: HIDService.root + "/.remove-recovery")
        if removalRecoveryPending {
            removalNotice = "偵測到中斷的移除，請從完整正式版的進階設定再按移除以復原或完成清理。"
        }
        refreshPermissions()
        configurationError = store.errorMessage
        do { registry = try ApplicationRegistry() }
        catch { configurationError = "App 保護清單無法載入；翻譯已停用。" }
    }
    func start() {
        guard !running else { return }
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
        engine.bindScreenshotFocus(to: screenshot)
        engine.setScreenshotHandler { [weak self] kind, source in self?.screenshot.requestCapture(kind, source: source) }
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
            let live = currentApplicationContext()
            return sourceSuspension(for: live == foreground ? context : live) == nil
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
            let isExit = name == NSWorkspace.didTerminateApplicationNotification
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? -1
                MainActor.assumeIsolated {
                    guard let self, self.running else { return }
                    guard pid > 0 else {
                        if isExit && self.recipientIndex.reviewAfterUnknownExit(recheck: self.liveRecipient) {
                            self.publish()
                        }
                        return
                    }
                    // Resolve the current occupant, never trust an old termination for a reused PID.
                    if let live = NSRunningApplication(processIdentifier: pid), !live.isTerminated {
                        self.updateRecipient(pid, with: self.applicationContext(live))
                        self.remoteRegistry.applicationLaunched(pid, path: live.executableURL?.path)
                    } else { self.updateRecipient(pid, with: nil) }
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
        remoteRegistry.onChange = { [weak self] in
            guard let self else { return }
            if self.remoteSources != self.remoteRegistry.statuses { self.remoteSources = self.remoteRegistry.statuses }
            self.publish()
        }
        observe(center, NSWorkspace.didTerminateApplicationNotification) { $0.remoteRegistry.maintain([]) }
        refreshPermissions()
        engine.setActivityHandler { [weak self] in self?.tick(inputActivity: true) }
        hidSlot.onOwnershipChange = { [weak self] in
            self?.tick()
            self?.continueRemovalIfReleased()
        }
        engine.start()
        publish()
        updateRuntimeTimer()
    }
    private func updateRuntimeTimer() {
        guard running, let snapshot = policy.current else { return }
        // Reuse the same one-shot timer for both monotonic deadlines.
        let uptimeExpiry = [calibration.status.deadline, chromePassThrough?.deadline].compactMap { $0 }.min().map {
            ((Date().timeIntervalSince1970 + max(0, $0 - ProcessInfo.processInfo.systemUptime)) * 100).rounded(.up) / 100
        }
        let deadline = ([pauseUntil, debugUntil].compactMap { $0?.timeIntervalSince1970 } + [uptimeExpiry].compactMap { $0 }).min()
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
        await screenshot.drainForTermination()
        let restored = await macBookKeyboard.restoreForTermination()
        macBookKeyboardStatus = macBookKeyboard.status
        return restored
    }
    func waitForInputRelease() async -> Bool {
        publish()
        return await hidSlot.waitForTermination { engine.hasDrainedInput }
    }
    func finishInputThread() async {
        await engine.stopAndWait()
    }
    func cancelTermination() {
        permissionRelaunchPending = false
        terminating = false
        publish()
    }
    func stop() {
        running = false
        chromePassThrough = nil
        retirePermissionProbe()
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
            if updateRecipient(pid, with: liveRecipient(pid)) { recipientsChanged = true }
        }
        if !inputActivity || !observations.isEmpty { screenshot.applyInputRouting(remoteRegistry.snapshot) }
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
        if !inputActivity || macBookKeyboardStatus.awaitingNeutral || calibration.status.phase == .waiting || recipientsChanged || previousStatus.manualPassThrough != next.manualPassThrough ||
            previousStatus.secureInput != next.secureInput || previousStatus.emergencyPaused != next.emergencyPaused ||
            previousAccessibility != next.accessibility || previousPosting != next.postAccess || previousListening != next.listenAccess {
            publish()
        }
        // Re-evaluate session, authorization and ownership before retrying a
        // delayed write. The native backend checks again at the actual setter.
        if sessionActive && !terminating && macBookKeyboardStatus.awaitingNeutral {
            macBookKeyboard.retryAfterModifierRelease()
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
    private func liveRecipient(_ pid: Int32) -> ApplicationContext? {
        guard let app = NSRunningApplication(processIdentifier: pid), let value = applicationContext(app),
              value.processID == pid else { return nil }
        return value
    }
    @discardableResult private func updateRecipient(_ pid: Int32, with value: ApplicationContext?) -> Bool {
        recipientIndex.update(pid, with: value, recheck: liveRecipient)
    }
    private func refreshRecipientContexts() {
        recipientIndex = RecipientContextIndex(RunningApplicationSnapshot.contexts(
            for: NSWorkspace.shared.runningApplications, registry: registry, overrides: settings.overrides))
        recipientOverrides = settings.overrides
    }
    private func refreshApplication() {
        foreground = currentApplicationContext()
        if foreground.processID > 0 { updateRecipient(foreground.processID, with: foreground) }
        if foreground.processID == ProcessInfo.processInfo.processIdentifier { refreshPermissions() }
        if macBookKeyboardStatus.awaitingNeutral { refreshMacBookKeyboard() }
        if foreground.processID != ProcessInfo.processInfo.processIdentifier { targetApp = foreground }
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
    func recheckKeyboard() {
        guard running, sessionActive, !terminating else { return }
        publish()
        refreshMacBookKeyboard()
        engine.maintain()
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
        input.foreground = foreground
        input.paused = terminating || paused || status.emergencyPaused
        input.manualPassThrough = status.manualPassThrough
        input.secureInput = IsSecureEventInputEnabled()
        input.session = sessionEpoch; input.sessionActive = sessionActive
        input.shortcutEnabled = settings.enabled && registry != nil && !store.requiresRecovery && (!settings.isAdvancedModeEnabled || !installationRecoveryPending)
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
        if let session = chromePassThrough {
            if let remote = session.resolve(foreground, uptime: ProcessInfo.processInfo.systemUptime,
                                             shortcutsEnabled: RuntimePolicySnapshot.permitsShortcuts(for: input)) {
                input.foreground = remote
            } else {
                chromePassThrough = nil
            }
        }
        if context != input.foreground { context = input.foreground }
        let previous = policy.current
        let snapshot = policy.transition(input)
        let tracksFinder = settings.finderEnabled && context.bundleID == "com.apple.finder"
        let observesWindow = snapshot.permitsShortcuts && (settings.altF4Enabled || tracksFinder || snapshot.permitsScreenshots) && context.mode.allowsTranslation
        engine.observeActiveWindow(processID: observesWindow ? context.processID : 0, finder: observesWindow && tracksFinder)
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
            let transportChanged = config.awaitingRawHIDTransport != shouldWaitForHID(config)
            guard deviceChanged || routingChanged || neutralChanged || recipientsChanged || transportChanged else { return }
            config.recipients = recipientContexts
            config.inputRouting = remoteRegistry.snapshot; config.deviceInputs = settings.effectiveDeviceInputs
            config.nativeMappingAwaitingNeutral = macBookKeyboardStatus.awaitingNeutral
            if deviceChanged { configureHIDTransport(&config) }
            else { config.awaitingRawHIDTransport = shouldWaitForHID(config) }
            lastEngineConfiguration = config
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
        configureHIDTransport(&config)
        // HID transports App-sensitive chords raw; annotated delivery supplies
        // receiving-App semantics. Classified remote sources keep separate ledgers.
        lastEngineConfiguration = config
        engine.update(config)
        inputSources.updateRuntimePolicy(snapshot, protection: sourceSuspension(for: context))
    }
    private func shouldWaitForHID(_ configuration: EngineConfiguration) -> Bool {
        configuration.enabled && configuration.destinationSemantics && hid?.rawTransportReady != true
    }
    private func configureHIDTransport(_ configuration: inout EngineConfiguration) {
        // Disable destination rewriting in the mailbox *before* a helper can
        // start translating. In the opposite direction wait for its exact ACK.
        if lastEngineConfiguration?.acceptsDestinationHID == true && !configuration.destinationSemantics {
            configuration.awaitingRawHIDTransport = false
            engine.update(configuration)
        }
        hid?.update(configuration, active: settings.usesHID && !macBookKeyboardStatus.restorePending)
        configuration.awaitingRawHIDTransport = shouldWaitForHID(configuration)
    }
    private func synchronizeHIDMode() {
        let wanted = !terminating && !removalInProgress && settings.usesHID && !backgroundInstallationNeeded
        let retired = !wanted && hidSlot.active != nil
        if retired { retirePermissionProbe() }
        let changed = hidSlot.synchronize(wanted: wanted)
        if retired { hidStatus = HIDStatus() }
        if changed && wanted { refreshBackgroundInputPermission() }
    }
    func setAdvancedModeEnabled(_ value: Bool) {
        guard !removalInProgress else { return }
        store.update { $0.isAdvancedModeEnabled = value }
        settings = store.settings; configurationError = store.errorMessage
        guard store.errorMessage == nil else { return }
        if !value { closeAdvancedMode() }
        restartToken &+= 1; publish(); refreshPermissions()
    }
    private func closeAdvancedMode() {
        driverActivation.stop(); driverCheckTask?.cancel(); driverCheckTask = nil
        driverApprovalLaunched = false
        driverNeedsVerification = true; retirePermissionProbe()
        driverVerification = .unchecked; backgroundInputVerification = .unchecked
        driverApprovalNotice = nil; backgroundInputNotice = nil
        diagnosticsEnabled = false; debugUntil = nil
        if settingsPage == .diagnostics { settingsPage = .general }
    }
    func installAdvancedBackend() {
        guard !removalInProgress, !removalRecoveryPending, settings.usesHID else { return }
        do { try BundledBackendInstaller.launch() }
        catch { driverApprovalNotice = error.localizedDescription }
    }
    func uninstallAdvancedBackend() {
        guard settings.isAdvancedModeEnabled, !removalInProgress, !terminating else { return }
        guard distributionSupportsSetup else {
            removalNotice = "此版本無法管理進階背景元件。請使用經正式簽署及公證的完整發行包。"
            return
        }
        guard !installationRecoveryPending else {
            removalNotice = "請先復原中斷的安裝，尚未移除背景元件。"
            return
        }
        let originalScope = settings.usesHID ? settings.keyboardScope : nil
        if settings.usesHID { setInputBackend(.eventTap) }
        guard store.errorMessage == nil, !settings.usesHID, settings.inputBackend == .eventTap else {
            removalNotice = "無法儲存一般模式設定，尚未移除。"
            return
        }
        removalInProgress = true
        removalOriginalScope = originalScope
        awaitingReleaseForRemoval = true
        removalNotice = "正在等待背景元件確認釋放鍵盤。"
        continueRemovalIfReleased()
    }

    private func continueRemovalIfReleased() {
        guard awaitingReleaseForRemoval else { return }
        guard running, !terminating, !settings.usesHID, hidSlot.active == nil,
              !hidSlot.releaseUnconfirmed, store.errorMessage == nil else {
            removalOriginalScope = nil
            awaitingReleaseForRemoval = false; removalInProgress = false
            removalNotice = "無法確認鍵盤已釋放或設定已變更，尚未移除。"
            return
        }
        guard !hidSlot.releasePending, hidSlot.retiringCount == 0 else { return }
        awaitingReleaseForRemoval = false
        let originalScope = removalOriginalScope
        removalOriginalScope = nil
        removalNotice = "正在請求管理員確認移除。"
        do {
            try BundledBackendInstaller.uninstall { [weak self] code in
                guard let self else { return }
                removalInProgress = false
                removalRecoveryPending = FileManager.default.fileExists(atPath: HIDService.root + "/.remove-recovery")
                switch code {
                case 0: removalNotice = "已移除本 App 背景元件。共用 Driver、服務、舊版 App 備份與使用者設定均保留。"
                case 20: removalNotice = "未找到已安裝的背景元件。"
                case 21:
                    if let originalScope {
                        removalNotice = restoreHIDAfterCancellation(scope: originalScope)
                            ? "已取消移除，已還原進階 HID 模式與鍵盤範圍設定。"
                            : "已取消移除，無法安全還原原本的 HID 設定，請檢查輸入模式與鍵盤範圍。"
                    } else {
                        removalNotice = "已取消管理員驗證，未執行移除。"
                    }
                case 22: removalNotice = "未通過安全檢查或其他安裝正在進行，未執行移除。"
                case 23: removalNotice = "移除未完成，先前狀態已還原。請檢查後再試。"
                case 24: removalNotice = "移除或還原不完整。請保留復原資料，再按移除嘗試還原。"
                case 25: removalNotice = "背景元件已停用並移出，暫存清理未完成。請再按移除完成清理。"
                default: removalNotice = "無法確認移除結果，請保留復原資料並確認背景元件狀態。"
                }
                publish()
            }
        } catch {
            removalInProgress = false
            removalNotice = error.localizedDescription
        }
    }

    private func restoreHIDAfterCancellation(scope: KeyboardScope) -> Bool {
        guard running, !terminating, !removalRecoveryPending, !installationRecoveryPending,
              !FileManager.default.fileExists(atPath: HIDService.root + "/.install-recovery"),
              !hidSlot.releasePending, !hidSlot.releaseUnconfirmed, hidSlot.retiringCount == 0,
              hidSlot.active == nil, store.errorMessage == nil, settings.isAdvancedModeEnabled,
              settings.inputBackend == .eventTap, settings.keyboardScope == .allKeyboards else { return false }
        store.update {
            $0.inputBackend = .deviceHID
            $0.keyboardScope = scope
        }
        settings = store.settings
        configurationError = store.errorMessage
        guard configurationError == nil, settings.usesHID, settings.keyboardScope == scope else { return false }
        restartToken &+= 1
        return true
    }

    func setLoginEnabled(_ value: Bool) {
        inputSources.setLoginEnabled(value); refreshPermissions()
    }
    func setEnabled(_ value: Bool) {
        store.update { $0.enabled = value }; settings = store.settings
        configurationError = store.errorMessage
        if value && store.errorMessage == nil { resume() } else { publish() }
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
        guard !removalInProgress else { return }
        store.update { $0.keyboardScope = value }; settings = store.settings
        configurationError = store.errorMessage; publish()
    }
    func setInputBackend(_ value: InputBackend) {
        guard settings.isAdvancedModeEnabled, !removalInProgress else { return }
        store.update { $0.inputBackend = value
            $0.keyboardScope = .allKeyboards
        }
        settings = store.settings; configurationError = store.errorMessage
        guard store.errorMessage == nil else { return }
        if !settings.usesHID { retirePermissionProbe() }
        // Restore native layout before starting HID, which already swaps these physical keys.
        // HID virtual output and uncaptured external keyboards can have different
        // Win modifiers. A session tap cannot identify which device sent S, so
        // do not claim Shift+Alt+S from another keyboard as a screenshot.
        restartToken &+= 1; publish()
    }
    private func retirePermissionProbe() {
        backgroundProbeID = nil; backgroundVerifiedAt = nil
        hid?.cancelPermissionProbe()
        backgroundInputVerification = .unchecked; backgroundInputNotice = nil
    }
    private func refreshBackgroundInputPermission() {
        guard settings.usesHID, let hid, backgroundProbeID == nil else { return }
        let id = UUID()
        backgroundProbeID = id
        backgroundInputVerification = .awaitingVerification
        hid.checkInputAccess { [weak self, weak hid] grant in
            guard let self, self.backgroundProbeID == id, let hid, self.hid === hid else { return }
            self.backgroundProbeID = nil
            guard self.settings.usesHID else { return }
            self.backgroundVerifiedAt = ProcessInfo.processInfo.systemUptime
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
        if preference.semantics == .automatic, preference.transport == .generic, !preference.learned {
            removeRemotePreference(preference.identity)
            return store.errorMessage == nil
        }
        guard settings.remoteSources.contains(where: { $0.identity == preference.identity }) || settings.remoteSources.count < 32 else {
            remotePreferenceNotice = "已達 32 個來源設定上限；請將不使用的來源恢復自動判定後再試。"
            return false
        }
        store.update {
            if let i = $0.remoteSources.firstIndex(where: { $0.identity == preference.identity }) { $0.remoteSources[i] = preference }
            else { $0.remoteSources.append(preference) }
        }
        settings = store.settings; remotePreferenceNotice = store.errorMessage
        configurationError = store.errorMessage
        if publishChanges { publish() }
        return store.errorMessage == nil && settings.remoteSources.contains(preference)
    }
    func setRemoteSemantics(_ semantics: RemoteSemantics, source: RemoteSourceStatus) {
        calibration.cancel(); synchronizeCalibrationStatus()
        let explicitTransport = settings.remoteSources.first { $0.identity == source.identity }?.transport ?? .generic
        saveRemotePreference(.init(identity: source.identity, semantics: semantics, transport: explicitTransport))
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
        removeRemotePreference(source.identity)
    }
    func removeRemotePreference(_ identity: String) {
        calibration.cancel(); synchronizeCalibrationStatus()
        store.update { $0.remoteSources.removeAll { $0.identity == identity } }
        remotePreferenceNotice = store.errorMessage
        settings = store.settings; configurationError = store.errorMessage; publish()
    }
    func discoverRemoteSources() { remoteRegistry.discover() }
    func endPendingRemoteWork(_ source: RemoteSourceStatus) {
        remotePreferenceNotice = remoteRegistry.endPendingWork(for: source) ?
            "已取消此主機上次的待處理操作，偏好設定保留。請放開按鍵，再從目前的控制端重新輸入。" :
            "遠端程序已改變，請重新偵測來源。"
    }
    var canCalibrateRemote: Bool { policy.current?.permitsShortcuts == true }
    private func synchronizeCalibrationStatus() {
        if calibrationStatus != calibration.status { calibrationStatus = calibration.status }
    }
    func setDeviceExperience(_ experience: DeviceExperience, identity: String) {
        guard (settings.deviceInputs.first { $0.identity == identity }?.experience ?? .windows) != experience else { return }
        guard experience == .windows || settings.deviceInputs.filter({ $0.experience == .nativeMac }).count < 16 else {
            devicePreferenceNotice = "已保存 16 個 Native Mac 偏好。請先移除不再使用的鍵盤設定。"
            return
        }
        store.update {
            $0.deviceInputs.removeAll { $0.identity == identity || $0.experience == .windows }
            if experience == .nativeMac { $0.deviceInputs.append(.init(identity: identity, experience: experience)) }
        }
        devicePreferenceNotice = store.errorMessage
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
    var needsReleaseConfirmation: Bool { hidSlot.releaseUnconfirmed }
    func restartByUser() {
        if hidSlot.releaseUnconfirmed {
            let alert = NSAlert()
            alert.messageText = "尚未確認背景元件已釋放鍵盤"
            alert.informativeText = "請先放開所有按鍵，確認實體鍵盤可正常使用。若仍不正常，請取消並保留暫停保護。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "已確認鍵盤正常，重新啟動")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        hidSlot.clearUnconfirmedRelease()
        resume()
    }
    private func resume() {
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
        settings = store.settings; configurationError = store.errorMessage; refreshApplication()
    }
    var requiresSettingsRecovery: Bool { store.requiresRecovery }
    func confirmSettingsReset() {
        guard store.requiresRecovery else { return }
        let alert = NSAlert()
        alert.messageText = "要備份無法讀取的設定並重設嗎？"
        alert.informativeText = "如果來自新版，請優先改用新版。重設會將原件保留在本機偏好設定，並關閉輸入轉換。"
        alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "備份並重設")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        store.resetUnreadableSettings()
        settings = store.settings; configurationError = store.errorMessage; refreshApplication()
    }
    func chooseApplication() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "選擇 App"
        panel.message = "先檢視目前適用的模式，確認後才儲存。"
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier, let registry else { return }
        let current = registry.mode(for: id, executablePath: bundle.executableURL?.path ?? "", overrides: settings.overrides)
        let alert = NSAlert(), picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 28))
        let choices = ApplicationMode.allCases
        picker.addItems(withTitles: choices.map(\.title)); picker.selectItem(withTitle: current.title)
        alert.messageText = id
        alert.informativeText = "目前適用「\(current.title)」。遠端與虛擬機模式會保留原始 Ctrl。停用延伸規則仍會轉換基本複製貼上。變更會套用到整個 App 的所有視窗與分頁。"
        alert.accessoryView = picker
        alert.addButton(withTitle: "儲存規則"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn, choices.indices.contains(picker.indexOfSelectedItem) else { return }
        assign(choices[picker.indexOfSelectedItem], bundleID: id)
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
