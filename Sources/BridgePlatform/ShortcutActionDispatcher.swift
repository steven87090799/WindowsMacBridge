import AppKit
import ApplicationServices
import Carbon
import BridgeCore
import CryptoKit

public struct SystemApplicationActivation: Sendable {
    private let action: @MainActor @Sendable () -> Void
    public init(_ action: @escaping @MainActor @Sendable () -> Void) { self.action = action }
    @MainActor public func activate() { action() }
}
@MainActor public protocol SystemApplicationOpening: Sendable {
    func open(bundleID: String) async throws -> SystemApplicationActivation?
}
@MainActor private final class NativeSystemApplicationOpener: SystemApplicationOpening {
    func open(bundleID: String) async throws -> SystemApplicationActivation? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let config = NSWorkspace.OpenConfiguration()
        // Opening is an OS operation which cannot be withdrawn once submitted. Defer
        // foreground activation until its completion passes the original work gate.
        config.activates = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        return .init { _ = app.activate() }
    }
}

/// A bounded mailbox separates the keyboard callback from AppKit, AX and pasteboard work.
/// Finder keeps temporary target digests. Only an active cut compares clipboard file URLs
/// in memory. Basic copy and ordinary paste bypass the mailbox. No text is read.
public final class ShortcutActionDispatcher: @unchecked Sendable {
    private struct Request: Sendable {
        let action: ShortcutAction
        let context: ApplicationContext
        let generation: UInt64
        let localGeneration: UInt64
        let deadline: Double
        let source: SourceWorkToken?
        let cutTicket: UInt64
        var windowTarget: FocusedWindowTarget?
        let authority: SourceWorkGate?
        let ruleID: String
        let permanentDeleteEnabled: Bool
        var fileDigests: Set<Data>?
    }
    private let lock = NSLock()
    private var pending = [Request?](repeating: nil, count: 16)
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var scheduled = false
    private var opening = 0
    private let rejectionNotice = DeferredSignalMailbox()
    private let finderChanges = DeferredSignalMailbox()
    private var clipboardPending = [Request?](repeating: nil, count: 16)
    private var clipboardReadIndex = 0, clipboardWriteIndex = 0, clipboardCount = 0
    private var clipboardScheduled = false
    private var generation: UInt64 = 0
    private var localGeneration: UInt64 = 0
    private var context = ApplicationContext()
    private var enabled = false
    private var finderEnabled = false
    private var finderPermanentDeleteEnabled = false
    private var epoch: UInt64 = 0
    private var message = ""
    private let marker: Int64
    private let authorization: (@MainActor @Sendable (ApplicationContext) -> Bool)?
    private let clock: @Sendable () -> Double
    private let systemOpener: (any SystemApplicationOpening)?
    private let terminalSelection: (@Sendable (Int32) async -> TerminalSelectionState)?
    private let terminalKeyEmitter: (@MainActor @Sendable (UInt16, Modifiers, ApplicationContext) -> Bool)?
    private let keyEmitter: (@MainActor @Sendable (UInt16, Modifiers, ApplicationContext) -> Bool)?
    private let finderPasteboard: @MainActor @Sendable () -> NSPasteboard
    private let finderFocus: (@Sendable (Int32) async -> FinderFocus)?
    private let finderSelection: (@Sendable () -> [URL])?
    private let finderFileReads = DispatchQueue(label: "WindowsMacBridge.finder.file-url", qos: .userInitiated)
    @MainActor private var readingFileURLs = false
    private let textFocus: (@Sendable (Int32) async -> Bool)?
    @MainActor private var cut = FinderCutState()
    @MainActor private var armedCut: Request?
    @MainActor private var copyOnlyTicket: UInt64?
    private let clipboardIntent = FinderClipboardIntent()
    public var hasPendingFinderCut: Bool { clipboardIntent.pending != 0 }
    var currentCutTicket: UInt64 { clipboardIntent.pending }
    public func observeNativeCopy() { clipboardIntent.observeCopy() }
    private var rejected: UInt64 = 0
    private var focusedWindow: FocusedWindowTarget?
    @MainActor private lazy var windowObserver = ActiveWindowObserver { [weak self] target in
        self?.updateFocusedWindow(target)
    }
    @MainActor var onFocusChange: (() -> Void)?
    @MainActor public var onScreenshot: (@MainActor @Sendable (ScreenshotKind, SourceWorkToken?) -> Void)?
    @MainActor var onStatusChange: (() -> Void)?

    public init(marker: Int64, authorization: (@MainActor @Sendable (ApplicationContext) -> Bool)? = nil,
                clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
                systemOpener: (any SystemApplicationOpening)? = nil,
                terminalSelection: (@Sendable (Int32) async -> TerminalSelectionState)? = nil,
                terminalKeyEmitter: (@MainActor @Sendable (UInt16, Modifiers, ApplicationContext) -> Bool)? = nil,
                keyEmitter: (@MainActor @Sendable (UInt16, Modifiers, ApplicationContext) -> Bool)? = nil,
                finderPasteboard: @escaping @MainActor @Sendable () -> NSPasteboard = { .general },
                finderFocus: (@Sendable (Int32) async -> FinderFocus)? = nil,
                finderSelection: (@Sendable () -> [URL])? = nil,
                textFocus: (@Sendable (Int32) async -> Bool)? = nil) {
        self.marker = marker; self.authorization = authorization; self.clock = clock; self.systemOpener = systemOpener
        self.terminalSelection = terminalSelection; self.terminalKeyEmitter = terminalKeyEmitter
        self.keyEmitter = keyEmitter; self.finderPasteboard = finderPasteboard; self.finderFocus = finderFocus
        self.textFocus = textFocus
        self.finderSelection = finderSelection
    }

    @MainActor public func observeActiveWindow(processID: Int32, finder: Bool = false) {
        windowObserver.follow(processID: processID, finder: finder)
    }
    @MainActor var captureWindow: FocusedWindowTarget? {
        lock.lock(); defer { lock.unlock() }
        return focusedWindow
    }
    /// Revoke immediately, even while the main actor is waiting for Finder.
    func observeFinderNavigation() {
        guard finderChanges.offer(1) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.windowObserver.refreshAfterInput()
            _ = self.finderChanges.take()
        }
    }

    @MainActor func updateFocusedWindow(_ target: FocusedWindowTarget?) {
        lock.lock()
        // Initial AX discovery and its retries do not mean the user changed
        // windows. A real transition first revokes the previous target.
        let previous = focusedWindow
        previous?.work.invalidate()
        focusedWindow = target
        lock.unlock()
        if let previous, target == nil || target?.processID != previous.processID ||
            target.map({ !CFEqual($0.window, previous.window) }) == true {
            onFocusChange?()
        }
    }

    /// Per-device preferences invalidate local work without revoking a remote source.
    public func cancelLocalPending() {
        lock.lock(); localGeneration &+= 1; lock.unlock()
    }

    /// UI/lifecycle path only. Synchronously invalidates queued work before a pause returns.
    public func cancelPending(disable: Bool = false) {
        lock.lock()
        generation &+= 1
        if disable { enabled = false }
        clipboardIntent.observeCopy()
        lock.unlock()
    }

    @discardableResult public func update(context: ApplicationContext, enabled: Bool,
                                         finderEnabled: Bool = false,
                                         finderPermanentDeleteEnabled: Bool = false,
                                         epoch: UInt64 = 0, waitForLock: Bool = false) -> Bool {
        if waitForLock { lock.lock() }
        else if !lock.try() { return false }
        if self.context != context || self.enabled != enabled || self.finderEnabled != finderEnabled ||
            self.finderPermanentDeleteEnabled != finderPermanentDeleteEnabled ||
            self.epoch != epoch {
            generation &+= 1
            self.context = context; self.enabled = enabled
            self.finderEnabled = finderEnabled
            self.finderPermanentDeleteEnabled = finderPermanentDeleteEnabled
            self.epoch = epoch
        }
        lock.unlock()
        return true
    }
    public func status() -> String {
        lock.lock(); defer { lock.unlock() }
        return message
    }
    public var rejectedCount: UInt64 { lock.lock(); defer { lock.unlock() }; return rejected }
    var hasPendingWork: Bool { lock.lock(); defer { lock.unlock() }; return scheduled || clipboardScheduled || opening > 0 }
    func noteRejectedAction() {
        guard rejectionNotice.offer(1) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.rejectionNotice.take() != 0 else { return }
            self.report("未能確認目前目標或動作佇列已滿，已略過這次轉換。")
            self.windowObserver.refreshAfterInput()
        }
    }
    /// try-lock only on the callback; on contention or overflow the request is dropped.
    @discardableResult public func submit(_ action: ShortcutAction, context expected: ApplicationContext,
        source: SourceWorkToken? = nil, authority: SourceWorkGate? = nil,
        expectedCut: UInt64? = nil, ruleID: String = "") -> Bool {
        guard lock.try() else { return false }
        let clipboard: Bool
        switch action { case .finder(.copy), .finder(.cut), .finder(.paste): clipboard = true; default: clipboard = false }
        guard enabled, context == expected, (clipboard ? clipboardCount < clipboardPending.count : count < pending.count) else { rejected &+= 1; lock.unlock(); return false }
        if case .finder = action, !finderEnabled { lock.unlock(); return false }
        let windowTarget: FocusedWindowTarget?
        if case .window = action {
            guard let target = focusedWindow, target.processID == expected.processID, target.work.isCurrent else {
                message = "目前沒有可確認的焦點視窗，未執行關閉。"
                rejected &+= 1; lock.unlock(); return false
            }
            windowTarget = target
        } else if case .screenshot = action {
            windowTarget = focusedWindow
        } else if case .finder = action, finderFocus == nil, action != .finder(.copy), action != .finder(.goToFolder),
                  action != .finder(.paste) || (expectedCut ?? clipboardIntent.pending) != 0 {
            guard let target = focusedWindow, target.processID == expected.processID,
                  target.work.isCurrent, target.finder != nil, !finderChanges.hasPending else {
                rejected &+= 1; lock.unlock(); return false
            }
            windowTarget = target
        } else { windowTarget = nil }
        let lifetime: Double
        switch action {
        case .textNavigation: lifetime = 0.15
        case .system: lifetime = 10 // Native App startup can exceed a keyboard action's 0.6s lifetime.
        default: lifetime = 0.6
        }
        if action == .finder(.copy) || action == .finder(.trash) || action == .finder(.permanentDelete) {
            clipboardIntent.observeCopy()
        }
        let ticket = action == .finder(.cut) ? clipboardIntent.beginCut() : (expectedCut ?? clipboardIntent.pending)
        let request = Request(action: action, context: context, generation: generation,
                                     localGeneration: localGeneration,
                                     deadline: clock() + lifetime, source: source, cutTicket: ticket,
                                     windowTarget: windowTarget, authority: authority, ruleID: ruleID,
                                     permanentDeleteEnabled: finderPermanentDeleteEnabled)
        let start: Bool
        if clipboard {
            clipboardPending[clipboardWriteIndex] = request
            clipboardWriteIndex = (clipboardWriteIndex + 1) % clipboardPending.count; clipboardCount += 1
            start = !clipboardScheduled; clipboardScheduled = true
        } else {
            pending[writeIndex] = request
            writeIndex = (writeIndex + 1) % pending.count; count += 1
            start = !scheduled; scheduled = true
        }
        lock.unlock()
        if start { Task { @MainActor [self] in await drain(clipboard: clipboard) } }
        return true
    }
    private func pop(clipboard: Bool) -> Request? {
        lock.lock(); defer { lock.unlock() }
        if clipboard {
            guard clipboardCount > 0 else { clipboardScheduled = false; return nil }
            let request = clipboardPending[clipboardReadIndex]; clipboardPending[clipboardReadIndex] = nil
            clipboardReadIndex = (clipboardReadIndex + 1) % clipboardPending.count; clipboardCount -= 1
            return request
        }
        guard count > 0 else { scheduled = false; return nil }
        let request = pending[readIndex]; pending[readIndex] = nil
        readIndex = (readIndex + 1) % pending.count; count -= 1
        return request
    }
    private func isCurrent(_ request: Request, ignoreDeadline: Bool = false) -> Bool {
        lock.lock()
        let current = enabled && generation == request.generation &&
            (request.source != nil || localGeneration == request.localGeneration) &&
            (ignoreDeadline || clock() < request.deadline)
        lock.unlock()
        return current && (request.windowTarget?.finder == nil || !finderChanges.hasPending) &&
            (request.authority?.isCurrent ?? true) &&
            (request.source?.validForAsyncWork ?? true) && (request.windowTarget?.work.isCurrent ?? true)
    }
    @MainActor private func report(_ value: String) {
        lock.lock()
        let changed = message != value
        message = value
        lock.unlock()
        if changed { onStatusChange?() }
    }
    @MainActor private func allowed(_ request: Request, ignoreDeadline: Bool = false) -> Bool {
        guard isCurrent(request, ignoreDeadline: ignoreDeadline) else { return false }
        if let authorization { return authorization(request.context) }
        return AXIsProcessTrusted() && CGPreflightPostEventAccess() &&
            !IsSecureEventInputEnabled() &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == request.context.processID
    }
    @MainActor private func drain(clipboard: Bool) async {
        while let request = pop(clipboard: clipboard) {
            guard allowed(request) else {
                if request.action == .finder(.cut) || request.action == .finder(.paste) {
                    finishCut(request.cutTicket)
                }
                if allowed(request, ignoreDeadline: true) { report("動作已逾時，請確認焦點後再試。") }
                else if case .finder = request.action, let target = request.windowTarget,
                        !target.work.isCurrent || finderChanges.hasPending {
                    report("Finder 目標已變更，已取消原本的操作。")
                }
                continue
            }
            switch request.action {
            case .textNavigation(let action):
                let textFocused: Bool
                if let textFocus { textFocused = await textFocus(request.context.processID) }
                else {
                    textFocused = await Task.detached(priority: .userInitiated) {
                        TextNavigationFocusReader.read(pid: request.context.processID)
                    }.value
                }
                guard allowed(request), let output = action.output(textFocused: textFocused),
                      emit(output.keyCode, output.modifiers, request: request) else {
                    if allowed(request, ignoreDeadline: true) { report("無法及時確認文字焦點，已取消導覽。") }
                    continue
                }
            case .terminalCopyOrInterrupt: await performTerminalCopy(request)
            case .system(let action):
                let bundle: String
                switch action {
                case .openFinder: bundle = "com.apple.finder"
                case .openSettings: bundle = "com.apple.systempreferences"
                case .activityMonitor: bundle = "com.apple.ActivityMonitor"
                }
                beginOpening(bundle, request: request)
            case .finder(let action): await performFinder(action, request: request)
            case .window(let action): await performWindow(action, request: request)
            case .screenshot(let kind): onScreenshot?(kind, request.source)
            }
        }
    }

    @MainActor private func performTerminalCopy(_ request: Request) async {
        guard request.context.mode == .terminal else { return }
        // Compatibility with an older HID helper action. Current rules rewrite
        // Ctrl+C synchronously, without any selection query or queue.
        guard allowed(request) else { return }
        _ = terminalKeyEmitter?(8, .command, request.context) ?? emit(8, .command, request: request)
    }

    @MainActor private func beginOpening(_ bundle: String, request: Request) {
        // NSWorkspace cannot withdraw a submitted launch. Keep at most two
        // outstanding even if the OS never finishes, and never hold the AX lane.
        lock.lock()
        guard opening < 2 else { lock.unlock(); report("已有兩個系統 App 正在開啟。"); return }
        opening += 1; lock.unlock()
        let opener = systemOpener ?? NativeSystemApplicationOpener()
        let gate = SourceWorkGate()
        let timeout = Task { @MainActor [weak self] in
            guard let seconds = self.map({ max(0, request.deadline - $0.clock()) }) else { return }
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, gate.isCurrent else { return }
            gate.invalidate()
            if self?.allowed(request, ignoreDeadline: true) == true { self?.report("開啟系統 App 逾時，已取消前景切換。") }
        }
        Task { @MainActor [weak self] in
            defer { timeout.cancel(); self?.finishOpening() }
            guard self?.allowed(request) == true else { return }
            do {
                let activation = try await opener.open(bundleID: bundle)
                guard gate.isCurrent, let self, allowed(request) else { return }
                if let activation { activation.activate() }
                else { report("找不到要求開啟的系統 App。") }
            } catch {
                if gate.isCurrent && self?.allowed(request) == true { self?.report("系統 App 開啟失敗。") }
            }
        }
    }
    private func finishOpening() {
        lock.lock(); opening -= 1; lock.unlock()
    }

    private func readFinderFocus(_ request: Request, cutting: Bool) async -> (FinderFocus, [URL])? {
        let pid = request.context.processID
        if let finderFocus { return (await finderFocus(pid), cutting ? finderSelection?() ?? [] : []) }
        guard let window = request.windowTarget, let baseline = window.finder else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> (FinderFocus, [URL])? in
            guard window.work.isCurrent,
                  let sample = FinderActionTarget.capture(pid: pid, window: window.window),
                  baseline.matches(sample.target), window.work.isCurrent else { return nil }
            return (sample.target.focus, cutting ? sample.selection : [])
        }.value
    }

    // Compare byte-exact local paths, without retaining file names in the
    // ticket, resolving aliases or touching the filesystem.
    private static func fileDigest(_ url: URL) -> Data? {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, url.port == nil,
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { return nil }
        return Data(SHA256.hash(data: Data(url.path.utf8)))
    }

    /// A promised file URL can synchronously block inside a provider. Reopen
    /// by name on a dedicated queue and admit at most one read, even after a
    /// timeout. No AppKit object or URL payload crosses back to the main actor.
    @MainActor private func matchesSelection(_ digests: Set<Data>, on board: NSPasteboard, revision: Int,
                                             request: Request, deadline: Double) async -> Bool {
        let remaining = deadline - clock()
        guard remaining > 0, !readingFileURLs, !digests.isEmpty,
              digests.count <= FinderFocusReader.selectionLimit, !Task.isCancelled else { return false }
        let name = board.name.rawValue
        let work = SourceWorkGate()
        let (results, completion) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            work.invalidate()
            completion.finish()
        }
        defer { timeout.cancel(); work.invalidate(); completion.finish() }
        readingFileURLs = true
        finderFileReads.async { [weak self] in
            let matches: Bool = autoreleasepool {
                let board = NSPasteboard(name: .init(rawValue: name))
                func valid() -> Bool {
                    guard work.isCurrent, let self, self.clock() < deadline,
                          self.clipboardIntent.isCurrent(request.cutTicket),
                          self.isCurrent(request, ignoreDeadline: true) else { return false }
                    return board.changeCount == revision
                }
                guard valid(), let items = board.pasteboardItems, items.count == digests.count else { return false }
                var expected = digests
                for item in items {
                    guard valid(), let value = item.string(forType: .fileURL), valid(),
                          value.utf8.count <= 32_768, let url = URL(string: value),
                          let key = Self.fileDigest(url), expected.remove(key) != nil else { return false }
                }
                return expected.isEmpty && valid()
            }
            Task { @MainActor [weak self] in
                self?.readingFileURLs = false
                completion.yield(matches)
                completion.finish()
            }
        }
        for await matches in results {
            return matches && !Task.isCancelled && clock() < deadline
        }
        return false
    }

    /// A cancelled V must release the original target digests as well as the
    /// atomic ticket. A later X may already own a different ticket.
    @MainActor private func finishCut(_ ticket: UInt64) {
        clipboardIntent.finish(ticket)
        guard armedCut?.cutTicket == ticket else { return }
        cut.cancel()
        armedCut = nil
        copyOnlyTicket = nil
    }

    @MainActor private func performFinder(_ action: FinderAction, request: Request) async {
        guard request.context.bundleID == "com.apple.finder" else { return }
        if action == .goToFolder {
            // This accelerator opens a prompt, even with no Finder selection.
            _ = emit(5, [.command, .shift], request: request)
            return
        }
        let pid = request.context.processID
        let pasteboard = finderPasteboard()
        cut.synchronize(epoch: request.generation)
        if let armedCut, !clipboardIntent.isCurrent(armedCut.cutTicket) || !isCurrent(armedCut, ignoreDeadline: true) {
            finishCut(armedCut.cutTicket)
        }
        if action == .copy {
            cut.cancel(); armedCut = nil
            _ = emit(8, .command, request: request); return
        }
        if action == .paste && request.cutTicket == 0 {
            _ = emit(9, .command, request: request); return
        }
        let expectedChange = (action == .cut || action == .paste) ? pasteboard.changeCount : 0
        if action == .paste {
            guard let armedCut, request.cutTicket == armedCut.cutTicket,
                  clipboardIntent.isCurrent(request.cutTicket),
                  cut.validate(changeCount: expectedChange, finderPID: pid, now: clock()) else {
                finishCut(request.cutTicket)
                report("原剪下未確認、已過期或剪貼簿已更新，未送出貼上。"); return
            }
        }
        var sample = await readFinderFocus(request, cutting: action == .cut)
        if sample?.0 == .unknown, action == .cut || action == .paste,
           allowed(request), clipboardIntent.isCurrent(request.cutTicket) {
            sample = await readFinderFocus(request, cutting: action == .cut)
        }
        guard let (focus, selection) = sample, focus != .unknown, allowed(request),
              (action != .cut && action != .paste) || (clipboardIntent.isCurrent(request.cutTicket) &&
                                                        pasteboard.changeCount == expectedChange) else {
            if action == .cut || action == .paste { finishCut(request.cutTicket) }
            report("Finder 焦點、選取或剪貼簿已改變，或逾時無法核對，已取消本次動作。")
            if request.windowTarget != nil { observeFinderNavigation() }
            return
        }
        switch action {
        case .copy, .cut:
            cut.cancel()
            armedCut = nil
            defer { if armedCut?.cutTicket != request.cutTicket { clipboardIntent.finish(request.cutTicket) } }
            let before = pasteboard.changeCount
            // A confirmed Finder file view can copy its selection even when AX
            // does not expose the selected item. Its clipboard acknowledgement
            // is required before it can authorize any move.
            let copiesFiles = action == .cut && FinderActionPolicy.inFileView(focus)
            let key: UInt16 = action == .cut && !copiesFiles ? 7 : 8
            guard copiesFiles || focus == .text else { report("無法確認剪下目標。"); return }
            guard clipboardIntent.isCurrent(request.cutTicket), emit(key, .command, request: request) else { return }
            // The original target is no longer needed after dispatch. Changing
            // tabs before V is intentional. Only a verified board can arm X.
            var dispatched = request
            dispatched.windowTarget = nil
            let acknowledgementDeadline = clock() + 0.4
            if copiesFiles {
                guard !selection.isEmpty, selection.count <= FinderFocusReader.selectionLimit else {
                    report("無法核對 Finder 選取項目，僅複製。")
                    return
                }
                let files = Set(selection.compactMap(Self.fileDigest))
                guard files.count == selection.count else { report("無法核對檔案來源，僅複製。"); return }
                dispatched.fileDigests = files
            }
            // Copy was already sent inside the request lifetime. Give its
            // metadata a separate bounded wait, while still checking the same
            // source, foreground, authorization and cancellation on every read.
            for _ in 0..<20 {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard clock() < acknowledgementDeadline, allowed(dispatched, ignoreDeadline: true),
                      clipboardIntent.isCurrent(request.cutTicket) else {
                    report("Finder 剪下已取消。")
                    return
                }
                let changed = pasteboard.changeCount
                if changed == before { continue }
                guard before < Int.max, changed == before + 1 else {
                    report("Finder 剪下未建立：剪貼簿來源無法確認。")
                    return
                }
                // Finder may publish the file type after its new revision is
                // first visible. Never accept it across a second revision.
                guard !copiesFiles || pasteboard.types?.contains(.fileURL) == true, pasteboard.changeCount == changed else { continue }
                if let files = dispatched.fileDigests {
                    guard await matchesSelection(files, on: pasteboard, revision: changed, request: dispatched,
                                                 deadline: acknowledgementDeadline) else {
                        report("無法及時核對 Finder 選取與剪貼簿，僅複製。")
                        return
                    }
                }
                guard allowed(dispatched, ignoreDeadline: true), clipboardIntent.isCurrent(request.cutTicket),
                      pasteboard.changeCount == changed, clock() < acknowledgementDeadline else {
                    report("剪貼簿與 Finder 選取項目無法核對，僅複製。")
                    return
                }
                cut.arm(changeCount: changed, finderPID: pid, now: clock())
                armedCut = dispatched
                copyOnlyTicket = copiesFiles ? nil : request.cutTicket
                if !copiesFiles { report("已確認文字剪下後的剪貼簿更新。") }
                else if request.source == nil { report("Finder 檔案已複製，移動資格最長 5 分鐘。") }
                else { report("Finder 檔案已複製，移動資格最長 5 分鐘。使用遠端桌面時，鍵盤閒置滿 60 秒請重新剪下。") }
                return
            }
            report("Finder 未確認有可移動的檔案，已清除剪下標記。")
        case .paste:
            guard let armedCut, armedCut.cutTicket == request.cutTicket,
                  isCurrent(armedCut, ignoreDeadline: true), clipboardIntent.isCurrent(request.cutTicket),
                  cut.validate(changeCount: expectedChange, finderPID: pid, now: clock()),
                  pasteboard.changeCount == expectedChange else {
                finishCut(request.cutTicket)
                report("來源或剪貼簿已改變，已取消貼上。"); return
            }
            let sameSource = armedCut.source == request.source
            let move = sameSource && copyOnlyTicket != request.cutTicket && FinderActionPolicy.allowsMove(focus: focus)
            guard !move || pasteboard.types?.contains(.fileURL) == true,
                  clipboardIntent.isCurrent(request.cutTicket), pasteboard.changeCount == expectedChange,
                  allowed(request) else {
                finishCut(request.cutTicket)
                report("檔案版本或焦點已改變，已取消貼上。"); return
            }
            if move {
                guard let files = armedCut.fileDigests,
                      await matchesSelection(files, on: pasteboard, revision: expectedChange,
                                             request: request, deadline: request.deadline) else {
                    finishCut(request.cutTicket)
                    report("無法再次核對剪下檔案，已取消移動。")
                    return
                }
                // A promised URL may have taken most of the request lifetime.
                // A tab change need not have delivered an AX notification.
                // Re-read the window, folder, focused element and selection
                // against the original V target, without extending its deadline.
                guard clipboardIntent.isCurrent(request.cutTicket), allowed(request),
                      isCurrent(armedCut, ignoreDeadline: true),
                      pasteboard.changeCount == expectedChange,
                      await readFinderFocus(request, cutting: false)?.0 == focus else {
                    finishCut(request.cutTicket)
                    report("移動前無法確認原本的 Finder 目標，已取消貼上。")
                    if request.windowTarget != nil { observeFinderNavigation() }
                    return
                }
            }
            let sent = emit(9, move ? [.command, .option] : .command, request: request) {
                // Both the slow provider and the final permission check can
                // outlive the ticket. Read the revision before checking time.
                guard pasteboard.changeCount == expectedChange, self.isCurrent(request),
                      self.armedCut?.cutTicket == request.cutTicket,
                      self.isCurrent(armedCut, ignoreDeadline: true),
                      self.cut.validate(changeCount: expectedChange, finderPID: pid, now: self.clock()) else { return false }
                return sameSource ? self.clipboardIntent.consume(request.cutTicket) :
                    self.clipboardIntent.isCurrent(request.cutTicket)
            }
            if sameSource || !sent { finishCut(request.cutTicket) }
            if sent {
                report(move ? "已送出 Finder 移動請求，請在 Finder 確認結果。" : "已送出 Finder 貼上請求。")
            } else {
                report("貼上前狀態已改變，已取消。")
            }
        case .open:
            _ = emit(focus == .files ? 31 : 36, focus == .files ? .command : [], request: request)
        case .rename:
            if focus == .files { _ = emit(36, [], request: request) }
            else { report("F2 改名略過：焦點不是可確認的檔案列表。") }
        case .trash:
            guard focus == .files || focus == .text else { report("無法確認刪除目標，已略過。"); return }
            if focus == .text && request.ruleID == "finder.deleteCtrlD" {
                _ = emit(2, .control, request: request)
            } else {
                let output = FinderActionPolicy.deleteOutput(focus: focus)
                _ = emit(output.keyCode, output.modifiers, request: request)
            }
        case .permanentDelete:
            guard request.permanentDeleteEnabled, focus == .files else {
                report("永久刪除略過：設定未啟用或焦點不是檔案列表。"); return
            }
            // Finder's own Delete Immediately (Option-Command-Delete) always asks
            // for confirmation. An in-App modal could not work here: clicking it
            // activated this App, so the Finder-frontmost check then dropped the
            // confirmed request, and the modal blocked every queued action.
            if emit(51, [.command, .option], request: request) {
                report("已請 Finder 永久刪除；請在 Finder 的確認視窗中決定。")
            }
        case .parentFolder:
            if FinderActionPolicy.inFileView(focus) { _ = emit(126, .command, request: request) }
            else { _ = emit(51, [], request: request) }
        case .newFolder:
            if FinderActionPolicy.inFileView(focus) { _ = emit(45, [.command, .shift], request: request) }
            else { report("新增資料夾略過：焦點不是可確認的 Finder 視窗。") }
        case .goToFolder: return // Handled without an AX selection above.
        }
    }

    @MainActor private func performWindow(_ action: WindowAction, request: Request) async {
        guard request.context.mode.allowsTranslation else { return }
        switch action {
        case .close:
            guard let target = request.windowTarget else { return }
            let closed = await Task.detached(priority: .userInitiated) { [self] in
                WindowCloseExecutor.close(target: target) {
                    self.isCurrent(request) && !IsSecureEventInputEnabled()
                }
            }.value
            guard allowed(request) else { return }
            report(closed ? "已請求關閉目前視窗；未儲存內容由 App 原生提示。" : "目前視窗沒有可用的 AX 關閉按鈕；未執行替代關窗或結束 App。")
        }
    }
    /// Complete key pairs, private source, marker and target PID. No global held modifiers.
    @MainActor private func emit(_ key: UInt16, _ modifiers: Modifiers, request: Request,
                                 ignoreDeadline: Bool = false, beforePost: () -> Bool = { true }) -> Bool {
        guard allowed(request, ignoreDeadline: ignoreDeadline) else { return false }
        if let keyEmitter { return beforePost() && keyEmitter(key, modifiers, request.context) }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            EventRewriter.apply(to: event, keyCode: key, modifiers: modifiers, marker: marker)
        }
        // Consume the move ticket after event preparation, immediately before
        // down. Never split a pair or retry after handing it to Finder.
        guard beforePost() else { return false }
        down.postToPid(request.context.processID)
        up.postToPid(request.context.processID)
        return true
    }
}

/// One AX element on the focus chain, from the focused element up to its window.
struct FinderAXNode: Sendable, Equatable {
    var role: String
    var subrole: String = ""
    var identifier: String = ""
    var description: String = ""
    /// Selection metadata from a file content container.
    var selectedFileURL = false
    var selectedItemRole = ""

    var isIconView: Bool { role == "AXCollection" && identifier == "IconView" }
    var hasFileSelection: Bool { selectedFileURL || (isIconView && selectedItemRole == kAXImageRole) }
}

enum FinderFocusReader {
    /// Roles that host Finder's file items in list, column, icon and gallery views.
    static let contentRoles: Set<String> = [kAXOutlineRole, kAXTableRole, kAXBrowserRole, kAXListRole, "AXCollection"]
    static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    /// Positive-evidence classification of a focus chain (focused element first,
    /// window last). `complete` is false when the walk failed or timed out.
    static func classify(_ chain: [FinderAXNode], complete: Bool) -> FinderFocus {
        // Text editing wins even on a partial chain: never turn typing into a file action.
        if chain.contains(where: { textRoles.contains($0.role) || $0.subrole == kAXSearchFieldSubrole }) { return .text }
        guard complete, let window = chain.last, window.role == kAXWindowRole else { return .unknown }
        if window.subrole != kAXStandardWindowSubrole { return .chrome }      // dialogs, panels, unknown windows
        if chain.contains(where: { $0.role == kAXSheetRole || $0.role == kAXToolbarRole }) { return .chrome }
        func mentionsSidebar(_ node: FinderAXNode) -> Bool {
            node.subrole == "AXSourceList" || node.identifier.range(of: "sidebar", options: .caseInsensitive) != nil ||
                node.description.range(of: "sidebar", options: .caseInsensitive) != nil
        }
        if chain.contains(where: mentionsSidebar) { return .sidebar }
        // File content: a content container inside a scroll area (column view: a browser).
        guard let index = chain.firstIndex(where: { contentRoles.contains($0.role) }) else { return .unknown }
        let container = chain[index]
        guard container.role == kAXBrowserRole ||
              chain[(index + 1)...].contains(where: { $0.role == kAXScrollAreaRole || $0.role == kAXBrowserRole }) else { return .unknown }
        return chain[...index].contains(where: \.hasFileSelection) ? .files : .folder
    }

    /// Bound the selection used to identify a file action. Never inspect
    /// selected text or infer filenames from accessibility labels.
    static let selectionLimit = 128
    /// Finder on macOS 27 can expose AXList → selected AXGroup → AXImage.
    /// Follow only a single unambiguous wrapper, never arbitrary descendants.
    private static func selectedFileURL(_ element: AXUIElement, deadline: Double) -> URL? {
        func file(_ node: AXUIElement) -> URL? {
            var url: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXURLAttribute as CFString, &url) == .success,
                  let value = url as? URL, value.isFileURL else { return nil }
            return value
        }
        if let direct = file(element) { return direct }
        var role: CFTypeRef?, children: CFArray?
        guard ProcessInfo.processInfo.systemUptime < deadline,
              AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXGroupRole,
              AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, 2, &children) == .success,
              let items = children as? [AXUIElement], items.count == 1, let child = items.first else { return nil }
        AXUIElementSetMessagingTimeout(child, 0.01)
        guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXImageRole else { return nil }
        return file(child)
    }

    private static func selectedURLs(_ element: AXUIElement, deadline: Double) -> [URL] {
        var children: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXSelectedChildrenAttribute as CFString,
                  0, selectionLimit + 1, &children) == .success,
              let items = children as? [AXUIElement], items.count <= selectionLimit else { return [] }
        var urls = [URL]()
        for child in items {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return [] }
            AXUIElementSetMessagingTimeout(child, 0.01)
            guard let value = selectedFileURL(child, deadline: deadline) else { return [] }
            urls.append(value)
        }
        return urls
    }

    static func read(pid: Int32, selection: inout [URL]?) -> FinderFocus {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.03)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unknown }
        var element = unsafeDowncast(focused, to: AXUIElement.self)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        var chain: [FinderAXNode] = []
        func string(_ element: AXUIElement, _ attribute: String) -> String {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? (value as? String ?? "") : ""
        }
        for _ in 0..<10 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return classify(chain, complete: false) }
            AXUIElementSetMessagingTimeout(element, 0.01)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success,
                  let role = value as? String else { return classify(chain, complete: false) }
            var node = FinderAXNode(role: role, subrole: string(element, kAXSubroleAttribute),
                                    identifier: string(element, kAXIdentifierAttribute))
            if contentRoles.contains(role) || role == kAXScrollAreaRole {
                node.description = string(element, kAXDescriptionAttribute)
                var sample: CFArray?
                if selection != nil, contentRoles.contains(role), selection?.isEmpty == true {
                    selection = selectedURLs(element, deadline: deadline)
                }
                // One selected child is enough to classify focus.
                if contentRoles.contains(role),
                   AXUIElementCopyAttributeValues(element, kAXSelectedChildrenAttribute as CFString, 0, 1, &sample) == .success,
                   let selected = (sample as? [AXUIElement])?.first {
                    AXUIElementSetMessagingTimeout(selected, 0.01)
                    if selectedFileURL(selected, deadline: deadline) != nil {
                        node.selectedFileURL = true
                    } else if node.isIconView {
                        // Finder icon view can expose a selected file image without AXURL.
                        node.selectedItemRole = string(selected, kAXRoleAttribute)
                    }
                }
            }
            chain.append(node)
            if role == kAXWindowRole { return classify(chain, complete: true) }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return classify(chain, complete: false) }
            element = unsafeDowncast(parent, to: AXUIElement.self)
        }
        return classify(chain, complete: false)
    }
}

enum WindowCloseExecutor {
    /// AXPress preserves the App's save prompt. Never retarget the queued request.
    static func close(target: FocusedWindowTarget, valid: () -> Bool) -> Bool {
        guard valid() else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.3
        let app = AXUIElementCreateApplication(target.processID)
        AXUIElementSetMessagingTimeout(app, 0.05)
        let window = target.window
        guard let first = FocusedWindowTarget.read(from: app), CFEqual(window, first) else { return false }
        AXUIElementSetMessagingTimeout(window, 0.05)
        var buttonValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &buttonValue) == .success,
              let buttonValue, CFGetTypeID(buttonValue) == AXUIElementGetTypeID() else { return false }
        let button = unsafeDowncast(buttonValue, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(button, 0.05)
        var enabled: CFTypeRef?
        guard AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &enabled) == .success,
              (enabled as? Bool) == true, valid(), ProcessInfo.processInfo.systemUptime < deadline else { return false }
        var frontmost: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &frontmost) == .success,
              (frontmost as? Bool) == true,
              let currentWindow = FocusedWindowTarget.read(from: app), CFEqual(window, currentWindow), valid(),
              ProcessInfo.processInfo.systemUptime < deadline else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }
}
