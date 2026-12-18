import AppKit
import Testing
import BridgeCore
@testable import BridgePlatform

private final class DeliveryJob: ScreenshotCaptureJob, @unchecked Sendable {
    func cancel(_ reason: ScreenshotFailure) {}
    func noteUserCancellation() {}
}
@MainActor private final class DeliveryDriver: ScreenshotCaptureDriving {
    var url: URL?
    var completion: (@Sendable (Int32, ScreenshotFailure?) -> Void)?
    func launch(to url: URL, kind: ScreenshotKind, processID: Int32,
                completion: @escaping @Sendable (Int32, ScreenshotFailure?) -> Void) throws -> any ScreenshotCaptureJob {
        self.url = url; self.completion = completion; return DeliveryJob()
    }
}
private final class ThumbnailBarrier: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var entered = false
    var hasEntered: Bool { lock.withLock { entered } }
    func prepare(_ png: Data) -> Data? {
        lock.withLock { entered = true }
        _ = release.wait(timeout: .now() + 10)
        return ScreenshotPreviewPreparation.thumbnail(png: png)
    }
}

@MainActor struct ScreenshotDeliveryTests {
    private func configure(_ manager: ScreenshotManager, hardwareFlags: CGEventFlags = []) -> (RuntimePolicyCoordinator, RuntimePolicyInput) {
        var input = RuntimePolicyInput(); input.backend = .deviceHID
        input.shortcutEnabled = true; input.screenshotEnabled = true
        input.foreground = .init(processID: .max, bundleID: "fixture", mode: .macOS)
        var policy = RuntimePolicyCoordinator()
        manager.applyRuntimePolicy(policy.transition(input), windowsKey: .option, printScreen: .snipping, hardwareFlags: hardwareFlags)
        return (policy, input)
    }
    @Test func clipboardFailureNeverAttemptsCompensatingOverwrite() {
        var calls = [String]()
        let result = ScreenshotClipboard.commit(NSPasteboardItem(), clear: { calls.append("clear") },
            write: { _ in calls.append("write"); return false })
        #expect(result == .writeFailed)
        #expect(calls == ["clear", "write"])
    }
    private func png(width: Int = 8) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    @Test(arguments: ScreenshotKind.allCases) func capturesNeverWaitForNativeFloatingThumbnail(kind: ScreenshotKind) throws {
        let url = URL(fileURLWithPath: "/tmp/owned-screenshot.png")
        let arguments = try NativeScreenshotCaptureDriver.arguments(kind: kind, destination: url, windowID: 42)
        #expect(!arguments.contains("-u") && !arguments.contains("-p"))
        #expect(arguments.first == "-x" && arguments.last == url.path)
        if kind == .region { #expect(arguments == ["-x", "-t", "png", "-i", "-s", url.path]) }
        if kind == .activeWindow { #expect(arguments == ["-x", "-t", "png", "-l", "42", url.path]) }
        #expect(throws: ScreenshotFailure.processFailure) {
            try NativeScreenshotCaptureDriver.arguments(kind: .activeWindow, destination: url)
        }
    }

    @Test func clipboardCommitsWhileThumbnailPreparationIsBlocked() async throws {
        let board = NSPasteboard(name: .init("FastDelivery-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        board.setString("previous fixture", forType: .string)
        let driver = DeliveryDriver(), barrier = ThumbnailBarrier()
        defer { barrier.release.signal() }
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true },
            captureDirectory: FileManager.default.temporaryDirectory, prepareThumbnail: barrier.prepare)
        defer { manager.stop() }
        _ = configure(manager)
        var previews = [ScreenshotPreview]()
        manager.onPreviewReady = { previews.append($0); return false }
        manager.requestCapture(.region)
        let url = try #require(driver.url); let bytes = try png(); try bytes.write(to: url)
        driver.completion?(0, nil)
        for _ in 0..<500 where !barrier.hasEntered { try await Task.sleep(for: .milliseconds(2)) }
        #expect(barrier.hasEntered)
        #expect(board.data(forType: .init("public.png")) == bytes)
        #expect(!manager.status.isBusy && manager.status.lastResult == "截圖已複製，可直接貼上")
        #expect(previews.isEmpty)
        barrier.release.signal()
        for _ in 0..<500 where previews.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(previews.count == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func pauseAfterCopySuppressesThePendingThumbnail() async throws {
        let board = NSPasteboard(name: .init("PausedPreview-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        let driver = DeliveryDriver(), barrier = ThumbnailBarrier()
        defer { barrier.release.signal() }
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true },
            captureDirectory: FileManager.default.temporaryDirectory, prepareThumbnail: barrier.prepare)
        defer { manager.stop() }
        var (policy, input) = configure(manager)
        var count = 0; manager.onPreviewReady = { _ in count += 1; return false }
        manager.requestCapture(.region); let url = try #require(driver.url)
        let bytes = try png(); try bytes.write(to: url); driver.completion?(0, nil)
        for _ in 0..<500 where !barrier.hasEntered { try await Task.sleep(for: .milliseconds(2)) }
        #expect(barrier.hasEntered && board.data(forType: .init("public.png")) == bytes)
        input.paused = true
        manager.applyRuntimePolicy(policy.transition(input), windowsKey: .option, printScreen: .snipping)
        barrier.release.signal()
        for _ in 0..<500 where FileManager.default.fileExists(atPath: url.path) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(count == 0 && !FileManager.default.fileExists(atPath: url.path))
        #expect(board.data(forType: .init("public.png")) == bytes)
    }

    @Test func newerCaptureReplacesAPendingPreviewWithoutRevertingClipboard() async throws {
        let board = NSPasteboard(name: .init("NewPreview-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        let driver = DeliveryDriver(), barrier = ThumbnailBarrier()
        defer { barrier.release.signal(); barrier.release.signal() }
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true },
            captureDirectory: FileManager.default.temporaryDirectory, prepareThumbnail: barrier.prepare)
        defer { manager.stop() }
        _ = configure(manager)
        var previews = [URL](); manager.onPreviewReady = { previews.append($0.sourceURL); return false }
        manager.requestCapture(.region); let first = try #require(driver.url)
        let bytes = try png(); try bytes.write(to: first); driver.completion?(0, nil)
        for _ in 0..<500 where !barrier.hasEntered { try await Task.sleep(for: .milliseconds(2)) }
        #expect(barrier.hasEntered && board.data(forType: .init("public.png")) == bytes)
        manager.requestCapture(.region); let second = try #require(driver.url)
        #expect(first != second)
        let newer = try png(width: 12)
        try #require(newer != bytes)
        try newer.write(to: second); driver.completion?(0, nil)
        for _ in 0..<500 where board.data(forType: .init("public.png")) != newer {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(board.data(forType: .init("public.png")) == newer)
        barrier.release.signal(); barrier.release.signal()
        for _ in 0..<500 where previews.isEmpty || FileManager.default.fileExists(atPath: first.path) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(previews == [second])
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(board.data(forType: .init("public.png")) == newer)
    }

    @Test func savedFullScreenOriginalSurvivesDeclinedPreview() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = NSPasteboard(name: .init("SavedOriginal-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        let driver = DeliveryDriver()
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true }, captureDirectory: folder)
        defer { manager.stop() }
        _ = configure(manager)
        var shown = false; manager.onPreviewReady = { value in shown = true; #expect(!value.ownsSourceFile); return false }
        manager.requestCapture(.fullScreenSave); let url = try #require(driver.url)
        try png().write(to: url); driver.completion?(0, nil)
        for _ in 0..<500 where !shown { try await Task.sleep(for: .milliseconds(2)) }
        #expect(shown && FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [false, true])
    func queuedNativeScreenshotKeepsItsOriginalSource(revoked: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let before = board.changeCount
        let driver = DeliveryDriver()
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true })
        defer { manager.stop() }
        _ = configure(manager)
        manager.requestCapture(.region)
        let complete = try #require(driver.completion)
        let origin = SourceWorkGate()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queued-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try png().write(to: url)
        manager.acceptNativeScreenshot(url, source: .init(origin: origin, frame: .init()))
        if revoked { origin.invalidate() }
        complete(1, .userCancelled)
        for _ in 0..<500 where manager.status.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!manager.status.isBusy)
        #expect((board.changeCount == before) == revoked)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [InputBackend.eventTap, .deviceHID])
    func oneListenerPairsBothChordsAcrossExcludedForeground(backend: InputBackend) throws {
        var policy = RuntimePolicyCoordinator(), input = RuntimePolicyInput()
        input.backend = backend
        input.screenshotEnabled = true
        input.shortcutEnabled = true
        let listener = ScreenshotKeyListener()
        func apply(_ mode: ApplicationMode) {
            input.foreground = .init(processID: 42, mode: mode)
            let snapshot = policy.transition(input)
            listener.update(policy: snapshot, enabled: snapshot.permitsScreenshots,
                            shortcut: .init(), routing: .init(), preferences: [], neutral: false) { _ in }
        }
        for key: UInt16 in [1, 21] {
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.eventSourceStateID, value: 1)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: 42)
            event.flags = key == 1 ? [.maskShift, .maskAlternate] : [.maskShift, .maskCommand]
            apply(.macOS)
            #expect(!listener.consume(.keyDown, event: event, secureInput: true))
            #expect(listener.consume(.keyDown, event: event, secureInput: false))
            apply(.remoteWindows)
            #expect(listener.consume(.keyUp, event: event, secureInput: false))
            #expect(listener.empty)
            #expect(!listener.consume(.keyDown, event: event, secureInput: false))
        }
    }

    @Test func syntheticNeutralCannotReleaseAHeldLocalScreenshotModifier() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let manager = ScreenshotManager(driver: DeliveryDriver(), clipboard: board, authorization: { true })
        defer { manager.stop() }
        _ = configure(manager, hardwareFlags: .maskControl)
        let neutral = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: false))
        neutral.flags = []
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 21, keyDown: true))
        key.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        key.setIntegerValueField(.eventSourceStateID, value: 1)
        key.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Int32.max))
        key.flags = [.maskShift, .maskCommand]
        _ = manager.handleNativeShortcut(.flagsChanged, event: neutral, secureInput: false)
        #expect(manager.handleNativeShortcut(.keyDown, event: key, secureInput: false) != nil)
        neutral.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        neutral.setIntegerValueField(.eventSourceStateID, value: 1)
        _ = manager.handleNativeShortcut(.flagsChanged, event: neutral, secureInput: false)
        #expect(manager.handleNativeShortcut(.keyDown, event: key, secureInput: false) == nil)
    }

    @Test func revokingUniversalControlBeforeNativeCaptureStartsCancelsTheRequest() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let driver = DeliveryDriver()
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true })
        defer { manager.stop() }
        _ = configure(manager)
        let pid = ProcessInfo.processInfo.processIdentifier
        let session = try #require(RemoteProcessResolver.birth(pid))
        let producer = RemoteProducer(processID: pid, identity: "uc-fixture", session: session, revision: 1,
                                      transport: .generic, confidence: .known, kind: .universalControl)
        manager.applyInputRouting(.init(producers: [producer]))
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 21, keyDown: true))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Int32.max))
        event.flags = [.maskShift, .maskCommand]
        #expect(manager.handleNativeShortcut(.keyDown, event: event, secureInput: false) == nil)
        producer.work.invalidate()
        manager.applyInputRouting(.init())
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(driver.completion == nil)
        manager.requestCapture(.region)
        #expect(driver.completion != nil)
        driver.completion?(1, .userCancelled)
    }

    @Test func nativeUserSaveInTemporaryFolderIsNeverOwned() async throws {
        let board = NSPasteboard(name: .init("NativeOwnership-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        let manager = ScreenshotManager(clipboard: board, authorization: { true })
        defer { manager.stop() }
        _ = configure(manager)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("native-user-save-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try png(); try bytes.write(to: url)
        manager.acceptNativeScreenshot(url)
        for _ in 0..<500 where manager.status.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        #expect(board.data(forType: .init("public.png")) == bytes)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}
