import AppKit
import ApplicationServices
import Carbon
import BridgeCore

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
/// Only a pending Finder cut compares file URLs in memory. No text is read. Basic copy/paste
/// rewrites bypass this mailbox; only Finder's file-move intent needs it.
public final class ShortcutActionDispatcher: @unchecked Sendable {
    private struct Request: Sendable {
        let action: ShortcutAction
        let context: ApplicationContext
        let generation: UInt64
        let localGeneration: UInt64
        let deadline: Double
        let source: SourceWorkToken?
        let cutTicket: UInt64
        let windowTarget: FocusedWindowTarget?
    }
    private let lock = NSLock()
    private var pending = [Request?](repeating: nil, count: 16)
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var scheduled = false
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
    private let textFocus: (@Sendable (Int32) async -> Bool)?
    @MainActor private var cut = FinderCutState()
    @MainActor private var armedCut: Request?
    private let clipboardIntent = FinderClipboardIntent()
    public var hasPendingFinderCut: Bool { clipboardIntent.pending != 0 }
    public func observeNativeCopy() { clipboardIntent.observeCopy() }
    private var rejected: UInt64 = 0
    private var focusedWindow: FocusedWindowTarget?
    @MainActor private lazy var windowObserver = ActiveWindowObserver { [weak self] target in
        self?.updateFocusedWindow(target)
    }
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

    @MainActor public func observeActiveWindow(processID: Int32) {
        windowObserver.follow(processID: processID)
    }

    @MainActor func updateFocusedWindow(_ target: FocusedWindowTarget?) {
        lock.lock(); defer { lock.unlock() }
        focusedWindow?.work.invalidate()
        focusedWindow = target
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
                                         epoch: UInt64 = 0) -> Bool {
        guard lock.try() else { return false }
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
    var hasPendingWork: Bool { lock.lock(); defer { lock.unlock() }; return scheduled || clipboardScheduled }
    /// try-lock only on the callback; on contention or overflow the request is dropped.
    @discardableResult public func submit(_ action: ShortcutAction, context expected: ApplicationContext, source: SourceWorkToken? = nil) -> Bool {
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
        } else { windowTarget = nil }
        let lifetime: Double
        switch action {
        case .textNavigation: lifetime = 0.15
        case .system: lifetime = 10 // Native App startup can exceed a keyboard action's 0.6s lifetime.
        default: lifetime = 0.6
        }
        if action == .finder(.copy) { clipboardIntent.observeCopy() }
        let ticket = action == .finder(.cut) ? clipboardIntent.beginCut() : clipboardIntent.pending
        let request = Request(action: action, context: context, generation: generation,
                                     localGeneration: localGeneration,
                                     deadline: clock() + lifetime, source: source, cutTicket: ticket,
                                     windowTarget: windowTarget)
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
        return current && (request.source?.validForAsyncWork ?? true) && (request.windowTarget?.work.isCurrent ?? true)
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
                if request.action == .finder(.cut) { clipboardIntent.finish(request.cutTicket) }
                pasteNormallyIfExpired(request)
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
                guard allowed(request), let output = action.output(textFocused: textFocused) else { continue }
                _ = emit(output.keyCode, output.modifiers, request: request)
            case .terminalCopyOrInterrupt: await performTerminalCopy(request)
            case .system(let action):
                let bundle: String
                switch action {
                case .openFinder: bundle = "com.apple.finder"
                case .openSettings: bundle = "com.apple.systempreferences"
                case .activityMonitor: bundle = "com.apple.ActivityMonitor"
                }
                do {
                    let activation = try await (systemOpener ?? NativeSystemApplicationOpener()).open(bundleID: bundle)
                    guard allowed(request) else { continue }
                    if let activation { activation.activate() }
                    else { report("找不到要求開啟的系統 App。") }
                } catch { if allowed(request) { report("系統 App 開啟失敗。") } }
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

    @MainActor private func pasteNormallyIfExpired(_ request: Request) {
        guard request.action == .finder(.paste), allowed(request, ignoreDeadline: true) else { return }
        if armedCut == nil || armedCut?.source == request.source { clipboardIntent.finish(request.cutTicket) }
        if emit(9, .command, request: request, ignoreDeadline: true) {
            report("Finder 焦點確認逾時，已送出一般貼上。")
        }
    }

    private func readFinderFocus(pid: Int32, cutting: Bool) async -> (FinderFocus, [URL]) {
        if let finderFocus { return (await finderFocus(pid), cutting ? finderSelection?() ?? [] : []) }
        return await Task.detached(priority: .userInitiated) {
            var selection: [URL]? = cutting ? [] : nil
            let focus = FinderFocusReader.read(pid: pid, selection: &selection)
            return (focus, selection ?? [])
        }.value
    }

    @MainActor private func matchesSelection(_ urls: [URL], on board: NSPasteboard) -> Bool {
        guard !urls.isEmpty, urls.count <= FinderFocusReader.selectionLimit,
              let items = board.pasteboardItems, items.count == urls.count else { return false }
        // Compare byte-exact local paths. No alias resolution, disk access or persisted names.
        func path(_ url: URL) -> Data? {
            guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
                  url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { return nil }
            return Data(url.path.utf8)
        }
        var expected = Set(urls.compactMap(path))
        guard expected.count == urls.count else { return false }
        for item in items {
            guard let value = item.string(forType: .fileURL), let url = URL(string: value),
                  let key = path(url), expected.remove(key) != nil else { return false }
        }
        return expected.isEmpty
    }

    @MainActor private func performFinder(_ action: FinderAction, request: Request) async {
        guard request.context.bundleID == "com.apple.finder" else { return }
        let pid = request.context.processID
        let pasteboard = finderPasteboard()
        let now = ProcessInfo.processInfo.systemUptime
        cut.synchronize(epoch: request.generation)
        if let armedCut, !clipboardIntent.isCurrent(armedCut.cutTicket) || !isCurrent(armedCut, ignoreDeadline: true) {
            cut.cancel()
            self.armedCut = nil
        }
        if action == .copy {
            cut.cancel(); armedCut = nil
            _ = emit(8, .command, request: request); return
        }
        if action == .paste, let armedCut, armedCut.source != request.source {
            // Another keyboard stream may paste, but cannot consume this file move.
            _ = emit(9, .command, request: request); return
        }
        if action == .paste && (request.cutTicket != armedCut?.cutTicket ||
            !cut.validate(changeCount: pasteboard.changeCount, finderPID: pid, now: now)) {
            clipboardIntent.finish(request.cutTicket)
            _ = emit(9, .command, request: request); return
        }
        var (focus, selection) = await readFinderFocus(pid: pid, cutting: action == .cut)
        if focus == .unknown, action == .cut || action == .paste,
           allowed(request), clipboardIntent.isCurrent(request.cutTicket) {
            // Finder can briefly leave its focus chain incomplete during tab navigation.
            // Give AX one more read within the same authorized clipboard request.
            try? await Task.sleep(for: .milliseconds(20))
            if allowed(request), clipboardIntent.isCurrent(request.cutTicket) {
                (focus, selection) = await readFinderFocus(pid: pid, cutting: action == .cut)
            }
        }
        guard allowed(request), action != .cut || clipboardIntent.isCurrent(request.cutTicket) else {
            if action == .cut { clipboardIntent.finish(request.cutTicket) }
            pasteNormallyIfExpired(request)
            return
        }
        cut.observe(action)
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
            guard emit(key, .command, request: request) else { return }
            guard copiesFiles else {
                if focus != .text { report("Finder 未確認檔案區域，已送出原生剪下。") }
                return
            }
            guard !selection.isEmpty else {
                report("無法核對 Finder 選取項目，僅複製。")
                return
            }
            // Copy was already sent inside the request lifetime. Give its
            // metadata a separate bounded wait, while still checking the same
            // source, foreground, authorization and cancellation on every read.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(20))
                guard isCurrent(request, ignoreDeadline: true), clipboardIntent.isCurrent(request.cutTicket) else {
                    report("Finder 剪下已取消。")
                    return
                }
                let changed = pasteboard.changeCount
                if changed == before { continue }
                guard changed == before + 1 else {
                    report("Finder 剪下未建立：剪貼簿來源無法確認。")
                    return
                }
                // Finder may publish the file type after its new revision is
                // first visible. Never accept it across a second revision.
                guard pasteboard.types?.contains(.fileURL) == true, pasteboard.changeCount == changed else { continue }
                guard matchesSelection(selection, on: pasteboard), allowed(request, ignoreDeadline: true),
                      clipboardIntent.isCurrent(request.cutTicket), pasteboard.changeCount == changed else {
                    report("剪貼簿與 Finder 選取項目無法核對，僅複製。")
                    return
                }
                cut.arm(changeCount: changed, finderPID: pid, now: ProcessInfo.processInfo.systemUptime)
                armedCut = request
                report("Finder 檔案已複製，等待移動貼上（5 分鐘內有效）。")
                return
            }
            report("Finder 未確認有可移動的檔案，已清除剪下標記。")
        case .paste:
            let count = pasteboard.changeCount
            // A destination folder may have no selection. The armed file clipboard and
            // Finder PID are the move authority; text editing always gets ordinary paste.
            let move = FinderActionPolicy.allowsMove(focus: focus) && pasteboard.types?.contains(.fileURL) == true &&
                clipboardIntent.isCurrent(request.cutTicket) && armedCut.map { isCurrent($0, ignoreDeadline: true) } == true &&
                cut.consume(changeCount: count, finderPID: pid, now: ProcessInfo.processInfo.systemUptime)
            cut.cancel()
            clipboardIntent.finish(request.cutTicket); armedCut = nil
            guard pasteboard.changeCount == count else { report("剪貼簿已改變，取消本次貼上。"); return }
            if emit(9, move ? [.command, .option] : .command, request: request) {
                if move { report("已送出 Finder 移動請求；由 Finder 處理確認與結果。") }
                else if focus == .unknown { report("Finder 焦點尚未確認，已送出一般貼上。") }
                else { report("已送出 Finder 貼上請求。") }
            }
        case .open:
            _ = emit(focus == .files ? 31 : 36, focus == .files ? .command : [], request: request)
        case .rename:
            if focus == .files { _ = emit(36, [], request: request) }
            else { report("F2 改名略過：焦點不是可確認的檔案列表。") }
        case .trash:
            let output = FinderActionPolicy.deleteOutput(focus: focus)
            _ = emit(output.keyCode, output.modifiers, request: request)
        case .permanentDelete:
            cut.cancel()
            guard finderPermanentDeleteEnabled, focus == .files else {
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
        case .goToFolder:
            _ = emit(5, [.command, .shift], request: request)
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
                                 ignoreDeadline: Bool = false) -> Bool {
        guard allowed(request, ignoreDeadline: ignoreDeadline) else { return false }
        if let keyEmitter { return keyEmitter(key, modifiers, request.context) }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            EventRewriter.apply(to: event, keyCode: key, modifiers: modifiers, marker: marker)
            event.postToPid(request.context.processID)
        }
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

    /// Capture a bounded, complete URL set only during explicit Finder cut.
    /// Never inspect selected text, filenames from labels, or document values.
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
                    var url: CFTypeRef?
                    if AXUIElementCopyAttributeValue(selected, kAXURLAttribute as CFString, &url) == .success,
                       let value = url as? URL, value.isFileURL {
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
