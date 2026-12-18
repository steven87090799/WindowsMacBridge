import AppKit
import ApplicationServices
import Carbon
import Foundation
import ImageIO
import BridgeCore

public enum ScreenshotClipboardResult: Equatable, Sendable {
    case success, unreadableImage, writeFailed
}

public struct ScreenshotImagePayload: Sendable {
    let png: Data
    public var encodedByteCount: Int { png.count }
}

private enum ScreenshotProcessedOutput: Sendable {
    case image(ScreenshotImagePayload), text(String)
}

/// ImageIO writes incrementally. Refuse a chunk before it can grow the encoded
/// buffer beyond its budget; a post-finalize size check alone is too late.
private final class PNGEncodingBuffer {
    let limit: Int
    private(set) var data = Data()
    private(set) var overflow = false
    init(limit: Int) { self.limit = limit; data.reserveCapacity(min(limit, 64 * 1024)) }
    func append(_ pointer: UnsafeRawPointer, count: Int) -> Int {
        guard !Task.isCancelled, !overflow, count >= 0, count <= limit - data.count else { overflow = true; return 0 }
        data.append(pointer.assumingMemoryBound(to: UInt8.self), count: count)
        return count
    }
}

public enum ScreenshotImagePreparation {
    static func encodePNG(_ image: CGImage, maximumBytes: Int = ImageMemoryBudget.maximumFileBytes) -> Result<ScreenshotImagePayload, ScreenshotFailure> {
        guard !Task.isCancelled else { return .failure(.policyCancelled) }
        guard maximumBytes > 0 else { return .failure(.encodeFailure) }
        let buffer = PNGEncodingBuffer(limit: min(maximumBytes, ImageMemoryBudget.maximumFileBytes))
        var callbacks = CGDataConsumerCallbacks(putBytes: { info, bytes, count in
            guard let info else { return 0 }
            return Unmanaged<PNGEncodingBuffer>.fromOpaque(info).takeUnretainedValue().append(bytes, count: count)
        }, releaseConsumer: nil)
        return withExtendedLifetime(buffer) {
            guard let consumer = CGDataConsumer(info: Unmanaged.passUnretained(buffer).toOpaque(), cbks: &callbacks),
                  let destination = CGImageDestinationCreateWithDataConsumer(consumer, "public.png" as CFString, 1, nil) else {
                return .failure(.encodeFailure)
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination), !buffer.overflow, !buffer.data.isEmpty else { return .failure(.encodeFailure) }
            return .success(ScreenshotImagePayload(png: buffer.data))
        }
    }
    /// Local image/bitmap objects never cross threads. Only immutable image data
    /// leaves the pool; AppKit UI and Clipboard remain on the main actor.
    public static func prepare(at url: URL) -> ScreenshotImagePayload? {
        try? prepareResult(at: url).get()
    }
    /// Peak transient memory: encoded snapshot (≤ maximumFileBytes) + decoded
    /// bitmap (≤ maximumDecodedBytes) + PNG output (≤ maximumFileBytes), then the
    /// pasteboard's copy of the output. The PNG fast path holds only the snapshot.
    public static func prepareResult(at url: URL) -> Result<ScreenshotImagePayload, ScreenshotFailure> {
        autoreleasepool {
            guard !Task.isCancelled else { return .failure(.policyCancelled) }
            let encoded: Data
            switch BoundedImageFile.read(url) {
            case .success(let data): encoded = data
            case .failure(let failure): return .failure(failure)
            }
            if url.pathExtension.lowercased() == "pdf" {
                return preparePDF(encoded)
            }
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(encoded as CFData, options),
                  CGImageSourceGetCount(source) > 0,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  let depth = (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue,
                  (1...64).contains(depth),
                  ImageMemoryBudget.allows(width: width, height: height, bytesPerPixel: 4 * ((depth + 7) / 8)) else {
                return .failure(.decodeFailure)
            }
            guard !Task.isCancelled else { return .failure(.policyCancelled) }
            // Already a valid, budget-checked PNG: hand over the same snapshot, no re-encode.
            if url.pathExtension.lowercased() == "png", encoded.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
               CGImageSourceGetType(source) as String? == "public.png" {
                return .success(ScreenshotImagePayload(png: encoded))
            }
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, options),
                  ImageMemoryBudget.allows(width: image.width, height: image.height,
                    bytesPerPixel: max(4, (image.bitsPerPixel + 7) / 8)),
                  image.bytesPerRow <= ImageMemoryBudget.maximumDecodedBytes / image.height else { return .failure(.decodeFailure) }
            guard !Task.isCancelled else { return .failure(.policyCancelled) }
            return encodePNG(image)
        }
    }

    private static func preparePDF(_ encoded: Data) -> Result<ScreenshotImagePayload, ScreenshotFailure> {
        guard let provider = CGDataProvider(data: encoded as CFData), let document = CGPDFDocument(provider),
              let page = document.page(at: 1), PDFImageBudget().allows(page) else { return .failure(.decodeFailure) }
        guard !Task.isCancelled else { return .failure(.policyCancelled) }
        let bounds = page.getBoxRect(.mediaBox).standardized
        guard bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0,
              (bounds.width * bounds.height).isFinite else { return .failure(.decodeFailure) }
        // PDF is an uncommon screenshot format. Bound its bitmap so a malformed
        // or enormous document cannot cause an unbounded allocation.
        guard bounds.width <= Double(ImageMemoryBudget.maximumDimension),
              bounds.height <= Double(ImageMemoryBudget.maximumDimension) else { return .failure(.decodeFailure) }
        let width = max(1, Int(ceil(bounds.width)))
        let height = max(1, Int(ceil(bounds.height)))
        guard ImageMemoryBudget.allows(width: width, height: height, bytesPerPixel: 4) else { return .failure(.decodeFailure) }
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .failure(.decodeFailure) }
        context.concatenate(page.getDrawingTransform(.mediaBox,
            rect: CGRect(x: 0, y: 0, width: width, height: height),
            rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard !Task.isCancelled else { return .failure(.policyCancelled) }
        guard let image = context.makeImage() else { return .failure(.decodeFailure) }
        return encodePNG(image)
    }
}

@MainActor public enum ScreenshotClipboard {
    // NSPasteboard has no compare-and-swap. Never restore a stale clipboard over a newer writer.
    static func commit(_ item: NSPasteboardItem, clear: () -> Void, write: (NSPasteboardItem) -> Bool) -> ScreenshotClipboardResult {
        clear()
        return write(item) ? .success : .writeFailed
    }
    public static func copyImage(at url: URL, to pasteboard: NSPasteboard) -> ScreenshotClipboardResult {
        guard let payload = ScreenshotImagePreparation.prepare(at: url) else { return .unreadableImage }
        return write(payload, to: pasteboard)
    }
    public static func write(_ payload: ScreenshotImagePayload, to pasteboard: NSPasteboard) -> ScreenshotClipboardResult {
        let item = NSPasteboardItem()
        guard item.setData(payload.png, forType: NSPasteboard.PasteboardType("public.png")) else { return .writeFailed }
        return commit(item, clear: { pasteboard.clearContents() }, write: { pasteboard.writeObjects([$0]) })
    }
    public static func writeText(_ text: String, to pasteboard: NSPasteboard) -> ScreenshotClipboardResult {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= ScreenshotTextBudget.maximumUTF8Bytes else { return .unreadableImage }
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return .writeFailed }
        return commit(item, clear: { pasteboard.clearContents() }, write: { pasteboard.writeObjects([$0]) })
    }
}

public struct ScreenshotStatus: Equatable, Sendable {
    public var tapActive = false
    public var issue: String?
    public var lastResult = "尚未啟用"
    public var lastCheck: Date?
    public var isBusy = false
    public var recognizingText = false
    public init() {}
}

/// The dedicated input loop sends only screenshot intents to this actor. File and pasteboard
/// work runs after the callback; no screen contents or ordinary keys are logged.
@MainActor public final class ScreenshotManager {
    public var onChange: ((ScreenshotStatus) -> Void)?
    /// Returning true transfers ownership of a temporary capture to the presenter.
    public var onPreviewReady: ((ScreenshotPreview) -> Bool)?
    public var onDismissPreview: (() -> Void)?
    public private(set) var status = ScreenshotStatus()
    public var logPath: String { logURL.path }

    private let fileManager: FileManager
    private let logURL: URL
    private let logger: BoundedDiagnosticLogger
    private var enabled = false
    private var captureAllowed = false
    private var accessibilityTrusted = false
    private var shortcut = ScreenshotShortcut()
    private var nativeTap: CFMachPort?
    isolated deinit {
        listener.stop()
        if let nativeTap { CFMachPortInvalidate(nativeTap) }
    }
    private var listener = ScreenshotKeyListener()
    private var capture = ScreenshotCaptureLifecycle()
    private var recovery = RecoveryPolicy()
    private var runtimePolicy: RuntimePolicySnapshot?
    private var policyEpoch: UInt64 = 0
    private var activeJob: (any ScreenshotCaptureJob)?
    /// The job's token and private output path. Only the matching completion
    /// may clear the job, and stop() removes an abandoned temporary capture.
    private var activeJobToken: ScreenshotCaptureLifecycle.Token?
    private var activeDestination: URL?
    static let temporaryCapturePrefix = "WindowsMacBridge Screenshot "
    private var sourceJob: SourceWorkToken?
    private var inputRouting = InputRoutingSnapshot()
    private var physicalPreferences: [DeviceInputPreference] = []
    private var jobKind: ScreenshotKind = .region
    private let driver: any ScreenshotCaptureDriving
    private let validatesNativeContext: Bool
    private var permissionRequested = false
    private let captureDirectoryOverride: URL?
    private let authorization: @MainActor () -> Bool
    private let clipboard: NSPasteboard
    private var jobTimer: DispatchSourceTimer?
    private var processing: Task<Result<ScreenshotProcessedOutput, ScreenshotFailure>, Never>?
    private let thumbnails = ScreenshotThumbnailQueue()
    private var previewPreparation: Task<Data?, Never>?
    private var previewGeneration: UInt64 = 0
    private let prepareThumbnail: @Sendable (Data) -> Data?
    private var textJobToken: ScreenshotCaptureLifecycle.Token?
    private let textRecognizer: any ScreenshotTextRecognizing
    private let textRecognitionEnabled: Bool
    private let prepareImage: @Sendable (URL) -> Result<ScreenshotImagePayload, ScreenshotFailure>
    private let captureTimeout: TimeInterval
    private var pendingNative: (url: URL, source: SourceWorkToken?)?
    private var nativeFileJob = false
    private var nativeSelectionOutstanding = false
    private var nativeSelectionCancelled = false

    public init(defaults: UserDefaults = .standard, fileManager: FileManager = .default,
                driver: (any ScreenshotCaptureDriving)? = nil, clipboard: NSPasteboard = .general,
                authorization: (@MainActor () -> Bool)? = nil,
                prepareImage: @escaping @Sendable (URL) -> Result<ScreenshotImagePayload, ScreenshotFailure> = ScreenshotImagePreparation.prepareResult,
                captureTimeout: TimeInterval = 120, captureDirectory: URL? = nil,
                textRecognizer: any ScreenshotTextRecognizing = IsolatedScreenshotTextRecognizer(),
                textRecognitionEnabled: Bool = ProductFeatures.screenshotTextRecognition,
                prepareThumbnail: @escaping @Sendable (Data) -> Data? = ScreenshotPreviewPreparation.thumbnail) {
        // Initialize the shared marker outside the native event callback.
        _ = EventRewriter.generatedEventMarker
        self.fileManager = fileManager
        self.driver = driver ?? NativeScreenshotCaptureDriver()
        self.clipboard = clipboard
        self.validatesNativeContext = authorization == nil
        self.captureDirectoryOverride = captureDirectory
        self.prepareImage = prepareImage
        self.prepareThumbnail = prepareThumbnail
        self.textRecognizer = textRecognizer
        self.textRecognitionEnabled = textRecognitionEnabled
        self.captureTimeout = captureTimeout.isFinite && captureTimeout > 0 ? min(120, captureTimeout) : 120
        self.authorization = authorization ?? { !IsSecureEventInputEnabled() && CGPreflightScreenCaptureAccess() }
        logURL = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/WindowsMacBridge/Screenshot.log")
        logger = BoundedDiagnosticLogger(url: logURL)
    }

    public func start(enabled: Bool) {
        self.enabled = enabled
        capture.configure(enabled: enabled, epoch: policyEpoch)
        guard enabled else { return }
        verifyAndRepair(reason: "App 啟動")

    }

    public func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        defer { syncListener() }
        enabled = value
        capture.configure(enabled: value, epoch: policyEpoch)
        recovery.reset()
        if value {
            if nativeTap.map({ CGEvent.tapIsEnabled(tap: $0) }) != true {
                verifyAndRepair(reason: "功能啟用")
            } else { setStatus(issue: nil, result: "截圖快捷鍵已就緒") }

        } else {
            dismissPreview()
            if nativeSelectionOutstanding { nativeSelectionCancelled = true }
            pendingNative = nil
            activeJob?.cancel(.policyCancelled)
            processing?.cancel(); jobTimer?.cancel(); jobTimer = nil
            if !keepListener { destroyNativeTap(keepReleases: true) }
            shortcut.reset()
            setStatus(issue: nil, result: "已關閉；macOS 原始快捷鍵直接通過")
            log(keepListener ? "目前 App 不套用截圖快捷鍵" : "停止接收新截圖快捷鍵")
        }
    }

    public func applyRuntimePolicy(_ policy: RuntimePolicySnapshot, windowsKey: WindowsKeyModifier,
                                   printScreen: PrintScreenBehavior,
                                   hardwareFlags: @autoclosure () -> CGEventFlags = CGEventSource.flagsState(.hidSystemState)) {
        guard runtimePolicy != policy || shortcut.windowsKeyModifier != windowsKey || shortcut.printScreenBehavior != printScreen else { return }
        let sameScreenshotKeys = shortcut.windowsKeyModifier == windowsKey && shortcut.printScreenBehavior == printScreen
        let nativeContinuity = sameScreenshotKeys && policy.permitsScreenshots &&
            runtimePolicy.map { $0.permitsScreenshots && policy.preservesModifiers(from: $0) } == true
        let preserveNativeJob = nativeContinuity && nativeFileJob
        if !nativeContinuity { dismissPreview() }
        if let previous = runtimePolicy {
            var normalized = policy.input
            normalized.foreground = previous.input.foreground
            // Native screenshot selection has no text-input layout semantics.
            normalized.layoutIdentity = previous.input.layoutIdentity
            normalized.layoutSupported = previous.input.layoutSupported
            normalized.diagnosticsEnabled = previous.input.diagnosticsEnabled
            if nativeSelectionOutstanding && (!sameScreenshotKeys || normalized != previous.input || !policy.permitsScreenshots) {
                nativeSelectionCancelled = true
            }
        }
        runtimePolicy = policy; policyEpoch = policy.generation
        if !nativeContinuity { pendingNative = nil }
        if !preserveNativeJob {
            activeJob?.cancel(.policyCancelled)
            processing?.cancel(); jobTimer?.cancel(); jobTimer = nil
            capture.configure(enabled: policy.permitsScreenshots, epoch: policyEpoch)
        }
        captureAllowed = policy.permitsScreenshots
        shortcut.windowsKeyModifier = windowsKey; shortcut.printScreenBehavior = printScreen
        setEnabled(policy.permitsScreenshots)
        syncListener(neutral: !InputEngine.modifiers(hardwareFlags()).isEmpty)
        if !enabled && !keepListener { destroyNativeTap(keepReleases: true) }
    }

    // An excluded foreground app gates new presses without churning a verified port.
    private var keepListener: Bool {
        guard let policy = runtimePolicy else { return false }
        return policy.permitsInput && policy.input.screenshotEnabled && !policy.input.nativeRestorePending
    }

    private func syncListener(neutral: Bool? = nil) {
        listener.update(policy: runtimePolicy, enabled: enabled && captureAllowed,
                        shortcut: shortcut, routing: inputRouting, preferences: physicalPreferences,
                        neutral: neutral) { [weak self, weak worker = listener] message in
            DispatchQueue.main.async { [weak self, weak worker] in
                guard let self, self.listener === worker else { return }
                switch message {
                case let .capture(kind, source, epoch):
                    guard self.policyEpoch == epoch else { return }
                    self.requestCapture(kind, source: source)
                case .escape(let epoch):
                    if self.policyEpoch == epoch && self.jobKind == .region { self.activeJob?.noteUserCancellation() }
                case .released:
                    if !self.enabled && !self.keepListener { self.destroyNativeTap(keepReleases: true) }
                case .disabled:
                    self.destroyNativeTap()
                    guard self.enabled else { return }
                    if self.recovery.mayRetry(at: ProcessInfo.processInfo.systemUptime) {
                        self.performVerification(reason: "截圖事件攔截停用")
                    } else { self.setStatus(issue: "截圖攔截反覆停用，請重新檢查。", result: "自動恢復已暫停") }
                }
            }
        }
    }

    public func applyInputRouting(_ routing: InputRoutingSnapshot) {
        inputRouting = routing
        syncListener()
        if !enabled && !keepListener && listener.empty { destroyNativeTap() }
        if pendingNative?.source?.isCurrent == false { pendingNative = nil }
        if sourceJob?.validForAsyncWork == false {
            dismissPreview()
            activeJob?.cancel(.policyCancelled); processing?.cancel(); capture.invalidate()
            sourceJob = nil
        }
    }
    public func applyPhysicalPreferences(_ preferences: [DeviceInputPreference]) {
        guard physicalPreferences != preferences else { return }
        physicalPreferences = Array(preferences.prefix(16))
        syncListener()
        // No physical device ID exists at this stage. Conservatively cancel local work;
        // a classified remote job has its own validity token and remains independent.
        if sourceJob == nil && (activeJob != nil || processing != nil) {
            activeJob?.cancel(.policyCancelled); processing?.cancel(); capture.invalidate()
        }
    }
    public func requestCapture(_ kind: ScreenshotKind, source: SourceWorkToken? = nil) {
        guard source?.validForAsyncWork ?? true, enabled, captureAllowed, let token = capture.begin() else { return }
        textJobToken = nil
        sourceJob = source
        nativeFileJob = false
        jobKind = kind
        beginCapture(token, kind: kind)
    }

    public func requestTextCapture() {
        guard textRecognitionEnabled, enabled, captureAllowed, let token = capture.begin() else { return }
        sourceJob = nil; nativeFileJob = false; textJobToken = token
        beginCapture(token, kind: .region)
    }
    public func cancelCapture() {
        guard capture.hasActiveCapture else { return }
        capture.invalidate(); pendingNative = nil
        activeJob?.cancel(.userCancelled); processing?.cancel()
        jobTimer?.cancel(); jobTimer = nil
        setStatus(issue: nil, result: "已取消；原剪貼簿保留")
    }

    public func stop() {
        dismissPreview()
        pendingNative = nil
        destroyNativeTap()
        shortcut.reset()
        enabled = false
        activeJob?.cancel(.policyCancelled)
        processing?.cancel(); jobTimer?.cancel(); jobTimer = nil
        capture.configure(enabled: false, epoch: policyEpoch)
        recovery.reset()
        accessibilityTrusted = false
        // A quit during capture never reaches finishCapture's cleanup; screen
        // contents must not stay in the temporary directory.
        if let destination = activeDestination, isTemporary(destination) { try? fileManager.removeItem(at: destination) }
        activeDestination = nil
    }
    private var privateDirectory: URL {
        fileManager.temporaryDirectory.appendingPathComponent("local.WindowsMacBridge.Captures", isDirectory: true)
    }
    private func isTemporary(_ url: URL) -> Bool {
        let folder = captureDirectoryOverride == nil ? privateDirectory : fileManager.temporaryDirectory
        return url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL
    }

    private var cleanupStarted = false
    private func prepareDirectory() -> Bool {
        if captureDirectoryOverride != nil { return true }
        let directory = privateDirectory
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            let attrs = try fileManager.attributesOfItem(atPath: directory.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { return false }
        } catch { return false }
        if validatesNativeContext && !cleanupStarted {
            cleanupStarted = true
            let prefix = Self.temporaryCapturePrefix
            let cutoff = Date().addingTimeInterval(-86400)
            DispatchQueue.global(qos: .utility).async {
                let manager = FileManager.default
                guard let files = manager.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                     options: [.skipsSubdirectoryDescendants]) else { return }
                for case let url as URL in files {
                    autoreleasepool {
                        guard url.lastPathComponent.hasPrefix(prefix), url.pathExtension == "png",
                              let attrs = try? manager.attributesOfItem(atPath: url.path),
                              attrs[.type] as? FileAttributeType == .typeRegular,
                              let created = attrs[.creationDate] as? Date, created < cutoff else { return }
                        try? manager.removeItem(at: url)
                    }
                }
            }
        }
        return true
    }

    public func verifyAndRepair(reason: String) {
        recovery.reset()
        performVerification(reason: reason)
    }

    private func performVerification(reason: String) {
        guard enabled else { return }
        status.lastCheck = Date()
        accessibilityTrusted = AXIsProcessTrusted()
        guard fileManager.isExecutableFile(atPath: "/usr/sbin/screencapture") else {
            destroyNativeTap()
            setStatus(issue: "找不到可執行的 macOS 截圖工具。", result: "檢查失敗")
            log("\(reason)：截圖工具不可執行")
            return
        }
        guard prepareDirectory(), fileManager.isWritableFile(atPath: captureDirectory(for: .region).path) else {
            destroyNativeTap()
            setStatus(issue: "截圖儲存位置不可寫。", result: "檢查失敗")
            log("\(reason)：截圖儲存位置不可寫")
            return
        }
        guard accessibilityTrusted else {
            destroyNativeTap()
            setStatus(issue: "截圖攔截需要輔助使用權限；授權後重新開啟 App 或開關。", result: "檢查失敗")
            log("\(reason)：輔助使用權限不可用")
            return
        }
        if validatesNativeContext && !CGPreflightPostEventAccess() {
            destroyNativeTap()
            setStatus(issue: "截圖快捷鍵需要輔助功能授權。", result: "截圖快捷鍵尚未就緒")
            return
        }
        if validatesNativeContext && !CGPreflightListenEventAccess() {
            destroyNativeTap()
            setStatus(issue: "截圖快捷鍵需要輸入監控授權。", result: "截圖快捷鍵尚未就緒")
            return
        }
        if validatesNativeContext {
            if let nativeTap, !CFMachPortIsValid(nativeTap) || !CGEvent.tapIsEnabled(tap: nativeTap) { destroyNativeTap() }
            createNativeTapIfNeeded()
        }
        if let nativeTap, CGEvent.tapIsEnabled(tap: nativeTap) {
            setStatus(issue: nil, result: "Win+Shift+S 使用 macOS 原生框選並自動複製")
            log("\(reason)：截圖事件攔截已就緒")
        } else {
            setStatus(issue: "未取得完整鍵盤事件；請確認輔助功能，授權後重新啟動 App。", result: "Windows 截圖快捷鍵尚未就緒")
            log("\(reason)：截圖 Event Tap 未取得完整鍵盤事件")
        }
    }

    public func reportConfigurationIssue(_ message: String) {
        guard enabled else { return }
        setStatus(issue: message, result: "配置需要處理")
        log("配置異常：\(message)")
    }

    public func recordRepair(_ message: String) {
        guard enabled else { return }
        log("已修復：\(message)")
    }

    private func createNativeTapIfNeeded() {
        guard nativeTap == nil else { return }
        let worker = listener
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let worker = Unmanaged<ScreenshotKeyListener>.fromOpaque(info).takeUnretainedValue()
            return worker.consume(type, event: event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: KeyboardEventTapCoverage.requiredEvents, callback: callback,
                userInfo: Unmanaged.passUnretained(worker).toOpaque()) else { return }
        nativeTap = port
        syncListener()
        guard worker.start(port) else { destroyNativeTap(); return }
        CGEvent.tapEnable(tap: port, enable: true)
        if !KeyboardEventTapCoverage.currentProcessIsVerified(tap: port) { destroyNativeTap() }
    }

    private func destroyNativeTap(keepReleases: Bool = false) {
        if keepReleases && !listener.empty { return }
        guard let nativeTap else { return }
        listener.stop()
        CGEvent.tapEnable(tap: nativeTap, enable: false)
        CFMachPortInvalidate(nativeTap)
        self.nativeTap = nil
        listener = ScreenshotKeyListener()
        status.tapActive = false
    }

    func handleNativeShortcut(_ type: CGEventType, event: CGEvent,
                              secureInput: @autoclosure () -> Bool = IsSecureEventInputEnabled()) -> Unmanaged<CGEvent>? {
        listener.consume(type, event: event, secureInput: secureInput()) ? nil : Unmanaged.passUnretained(event)
    }

    private func dismissPreview() {
        previewGeneration &+= 1
        previewPreparation?.cancel(); previewPreparation = nil
        thumbnails.cancelPending()
        onDismissPreview?()
    }

    private func beginCapture(_ token: ScreenshotCaptureLifecycle.Token, kind: ScreenshotKind) {
        guard sourceJob?.validForAsyncWork ?? true, capture.isCurrent(token) else {
            if textJobToken == token { textJobToken = nil }
            _ = capture.complete(token); updateWorkStatus(); return
        }
        if textJobToken != token { textJobToken = nil }
        dismissPreview()
        jobKind = kind
        // An explicit screenshot is the only general-mode action that may request
        // screen recording. Never request it during startup or a status check.
        if validatesNativeContext && !CGPreflightScreenCaptureAccess() && !permissionRequested {
            permissionRequested = true; _ = CGRequestScreenCaptureAccess()
        }
        guard isAuthorized() else {
            if textJobToken == token { textJobToken = nil }
            if capture.complete(token) { setStatus(issue: "螢幕錄製權限不可用。", result: "permissionDenied") }
            return
        }
        guard kind == .fullScreenSave || prepareDirectory() else {
            if capture.complete(token) { setStatus(issue: "無法建立私人截圖暫存資料夾。", result: "writeFailed") }
            return
        }
        let destination = captureURL(for: kind)
        activeDestination = destination
        scheduleCaptureTimeout(token)
        jobKind = kind
        setStatus(issue: nil, result: kind == .region ? "正在框選截圖" : "正在截圖")
        do {
            activeJobToken = token
            activeJob = try driver.launch(to: destination, kind: kind,
                processID: runtimePolicy?.input.foreground.processID ?? 0) { [weak self] code, failure in
                Task { @MainActor [weak self] in
                    await self?.finishCapture(exitCode: code, failure: failure, url: destination, token: token)
                }
            }
        } catch {
            jobTimer?.cancel(); jobTimer = nil
            if activeJobToken == token { activeJobToken = nil; activeJob = nil }
            if isTemporary(destination) { try? fileManager.removeItem(at: destination) }
            if activeDestination == destination { activeDestination = nil }
            if textJobToken == token { textJobToken = nil }
            guard capture.complete(token) else { return }
            setStatus(issue: "無法啟動 macOS 截圖工具：\(error.localizedDescription)", result: "processFailure")
            log("截圖工具啟動失敗：\(error.localizedDescription)")
        }
    }

    private func scheduleCaptureTimeout(_ token: ScreenshotCaptureLifecycle.Token) {
        jobTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + captureTimeout)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.capture.isCurrent(token) else { return }
                self.capture.invalidate()
                self.processing?.cancel(); self.activeJob?.cancel(.timedOut)
                self.setStatus(issue: "截圖工作逾時。", result: "timedOut")
            }
        }
        jobTimer = timer; timer.resume()
    }

    private func finishCapture(exitCode: Int32, failure: ScreenshotFailure?, url: URL, token: ScreenshotCaptureLifecycle.Token) async {
        // Location alone never grants ownership of a system-created file.
        let temporary = !nativeFileJob && isTemporary(url)
        var previewOwnsTemporary = false
        defer {
            if temporary && !previewOwnsTemporary { try? fileManager.removeItem(at: url) }
            if activeDestination == url { activeDestination = nil }
            if textJobToken == token { textJobToken = nil }
            updateWorkStatus()
            if let pending = pendingNative {
                pendingNative = nil
                acceptNativeScreenshot(pending.url, source: pending.source)
            }
        }
        // A late completion of an older job must not drop the current job's handle.
        if activeJobToken == token { activeJob = nil; activeJobToken = nil }
        guard capture.isCurrent(token), sourceJob?.validForAsyncWork ?? true else {
            jobTimer?.cancel(); jobTimer = nil
            _ = capture.complete(token); return
        }
        let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
        if let failure = failure ?? ScreenshotFailure.classify(exitCode: exitCode, hasImage: (size?.intValue ?? 0) > 0,
            permission: isAuthorized(), writable: nativeFileJob || fileManager.isWritableFile(atPath: url.deletingLastPathComponent().path),
            interactive: jobKind == .region) {
            guard capture.complete(token) else { return }
            jobTimer?.cancel(); jobTimer = nil
            setStatus(issue: failure == .userCancelled ? nil : "截圖失敗：\(failure.rawValue)", result: failure.rawValue)
            return
        }
        let prepare = prepareImage
        let recognizesText = textJobToken == token
        // OS-owned native files already have the system's own floating thumbnail.
        let preparesPreview = onPreviewReady != nil && !nativeFileJob && !recognizesText
        let generation = previewGeneration
        let previewSource = sourceJob
        let recognizer = textRecognizer
        let work = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return Result<ScreenshotProcessedOutput, ScreenshotFailure>.failure(.policyCancelled) }
            let result = prepare(url)
            guard !Task.isCancelled else { return .failure(.policyCancelled) }
            switch result {
            case .failure(let failure): return .failure(failure)
            case .success(let image):
                if recognizesText {
                    let text = await recognizer.recognize(png: image.png)
                    return Task.isCancelled ? .failure(.policyCancelled) : text.map { .text($0) }
                }
                return .success(.image(image))
            }
        }
        processing = work
        setStatus(issue: nil, result: recognizesText ? "正在本機辨識文字…" : "正在處理截圖")
        let payload = await work.value
        processing = nil; jobTimer?.cancel(); jobTimer = nil
        // Off/on while decoding or while the native selection UI is open must
        // not let the previous capture overwrite Clipboard or status.
        guard capture.isCurrent(token), sourceJob?.validForAsyncWork ?? true else { _ = capture.complete(token); return }
        guard isAuthorized() else {
            if capture.complete(token) { setStatus(issue: "螢幕錄製權限不可用。", result: "permissionDenied") }
            return
        }
        guard capture.complete(token) else { return }
        let output: ScreenshotProcessedOutput
        switch payload {
        case .success(let value): output = value
        case .failure(let failure):
            let message: String
            switch failure {
            case .textNotFound: message = "未找到可辨識文字；原剪貼簿保留。"
            case .textTooLarge: message = "文字超過 64 KiB 或 1,000 行；請縮小框選範圍。"
            case .recognitionFailure: message = "文字辨識未完成；請重新框選較清楚的文字。"
            case .timedOut where recognizesText: message = "文字辨識逾時；請縮小框選範圍後重試。"
            default: message = "截圖處理失敗：\(failure.rawValue)"
            }
            setStatus(issue: message, result: failure.rawValue)
            return
        }
        if case .text(let text) = output {
            if ScreenshotClipboard.writeText(text, to: clipboard) == .success {
                setStatus(issue: nil, result: "已複製 \(text.count) 字；可直接貼上")
            } else { setStatus(issue: "文字無法寫入剪貼簿。", result: "writeFailed") }
            return // Never log recognized text or retain it in status/preferences.
        }
        guard case .image(let image) = output else { return }
        let result = ScreenshotClipboard.write(image, to: clipboard)
        switch result {
        case .unreadableImage:
            setStatus(issue: "圖片已儲存，但無法讀取以複製到剪貼簿。", result: "儲存成功、複製失敗")
            log("截圖無法讀取以複製（\(jobKind)）")
            return
        case .writeFailed:
            setStatus(issue: temporary ? "截圖無法寫入剪貼簿，暫存圖不會保留。" : "圖片已儲存，但無法寫入剪貼簿。",
                      result: temporary ? "複製失敗" : "儲存成功、複製失敗")
            log("截圖剪貼簿寫入失敗（\(jobKind)）")
            return
        case .success: break
        }
        setStatus(issue: nil, result: "截圖已複製，可直接貼上")
        // Copy is committed before optional UI work. A slow thumbnail cannot
        // delay pasting, and a newer capture/policy change invalidates this UI.
        log(temporary ? "截圖已複製（\(jobKind)）" : "截圖已儲存並複製（\(jobKind)）")
        if preparesPreview {
            let prepare = prepareThumbnail
            let bytes = image.png
            let work = Task(priority: .utility) { [thumbnails] in
                await thumbnails.prepare(bytes, using: prepare)
            }
            previewPreparation = work
            let thumbnail = await work.value
            guard previewGeneration == generation else { return }
            previewPreparation = nil
            guard !work.isCancelled, enabled, captureAllowed,
                  previewSource?.validForAsyncWork ?? true, let thumbnail else { return }
            let accepted = onPreviewReady?(.init(thumbnailPNG: thumbnail, sourceURL: url, ownsSourceFile: temporary)) == true
            previewOwnsTemporary = accepted && temporary
        }
    }

    private func isAuthorized() -> Bool {
        // A native screenshot has already been captured by macOS. Reading that
        // explicitly marked file needs no new screen capture permission.
        if nativeFileJob && validatesNativeContext {
            guard !IsSecureEventInputEnabled() else { return false }
        } else if !authorization() { return false }
        guard validatesNativeContext, let policy = runtimePolicy else { return true }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == policy.input.foreground.processID,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session[kCGSessionOnConsoleKey as String] as? Bool) == true &&
            (session[kCGSessionLoginDoneKey as String] as? Bool) == true &&
            (session[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == getuid()
    }

    private func captureURL(for kind: ScreenshotKind) -> URL {
        let directory = captureDirectory(for: kind)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = Self.temporaryCapturePrefix + "\(formatter.string(from: Date()))-\(UUID().uuidString).png"
        return directory.appendingPathComponent(name)
    }

    /// Compatibility seam for replaying older native-file jobs in tests. Production uses the capture driver.
    /// Keep cancellation across Pause/resume until a new screenshot shortcut.
    /// A late file from macOS's still-open selection must not acquire a new epoch.
    func noteNativeScreenshotShortcut() {
        nativeSelectionOutstanding = true; nativeSelectionCancelled = false
    }
    func acceptNativeScreenshot(_ url: URL, source: SourceWorkToken? = nil) {
        guard !nativeSelectionCancelled else { nativeSelectionOutstanding = false; return }
        nativeSelectionOutstanding = false
        guard enabled, captureAllowed, source?.validForAsyncWork ?? true else { return }
        guard let token = capture.begin() else { pendingNative = (url, source); return }
        textJobToken = nil
        sourceJob = source; nativeFileJob = true; jobKind = .fullScreen
        scheduleCaptureTimeout(token)
        setStatus(issue: nil, result: "正在複製 macOS 截圖")
        Task { [weak self] in
            await self?.finishCapture(exitCode: 0, failure: nil, url: url, token: token)
        }
    }

    private func captureDirectory(for kind: ScreenshotKind) -> URL {
        if let captureDirectoryOverride { return captureDirectoryOverride }
        // Save-to-disk is explicit (Win+PrintScreen). Region/native shortcuts
        // use a private temporary file; no Desktop watch or folder TCC at launch.
        return kind == .fullScreenSave ? desktopDirectory() : privateDirectory
    }

    private func desktopDirectory() -> URL {
        fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    }

    private func setStatus(issue: String?, result: String) {
        status.issue = issue
        status.lastResult = result
        status.tapActive = enabled && (nativeTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false)
        status.isBusy = capture.hasActiveCapture
        status.recognizingText = processing != nil && textJobToken != nil
        onChange?(status)
    }
    private func updateWorkStatus() {
        let busy = capture.hasActiveCapture, text = processing != nil && textJobToken != nil
        guard status.isBusy != busy || status.recognizingText != text else { return }
        status.isBusy = busy; status.recognizingText = text; onChange?(status)
    }

    private func log(_ message: String) {
        logger.log(message)
    }
}
