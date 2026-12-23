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
    private(set) var launches = 0
    var completion: (@Sendable (Int32, ScreenshotFailure?) -> Void)?
    func launch(to url: URL, kind: ScreenshotKind, processID: Int32,
                completion: @escaping @Sendable (Int32, ScreenshotFailure?) -> Void) throws -> any ScreenshotCaptureJob {
        launches += 1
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
    @Test func boundedInboxExpiresOldRequestsAndPairsOnlyTheCurrentEscape() throws {
        var lifecycle = ScreenshotCaptureLifecycle()
        lifecycle.configure(enabled: true)
        let first = lifecycle.begin()
        let token = try #require(first)
        let inbox = ScreenshotKeyInbox()
        #expect(inbox.offer(.capture(.region, nil, 1, 0, 100)))
        for _ in 0..<1000 {
            #expect(!inbox.offer(.capture(.fullScreen, nil, 1, 0, 101)))
            #expect(!inbox.offer(.escape(token)))
        }
        let batch = inbox.take()
        #expect(batch.rejected && batch.escape == token && batch.capture?.kind == .region)
        #expect(batch.capture?.current(at: 200) == true)
        #expect(batch.capture?.current(at: 600_000_100) == false)
        _ = lifecycle.complete(token)
        let next = lifecycle.begin()
        #expect(next != batch.escape)
        #expect(inbox.offer(.released))
        #expect(inbox.take().capture == nil)
    }

    @Test func cancellingAPendingRegionPreservesOtherSignalsAndTheNextPress() {
        let inbox = ScreenshotKeyInbox()
        #expect(inbox.offer(.capture(.region, nil, 4, 7, 100)))
        #expect(!inbox.offer(.released))
        #expect(!inbox.offer(.capture(.region, nil, 4, 7, 101)))
        inbox.cancelPendingLocalRegion(epoch: 4, focus: 7, at: 102)
        #expect(!inbox.offer(.capture(.region, nil, 4, 7, 103)))
        let batch = inbox.take()
        #expect(batch.released && !batch.rejected && batch.capture?.timestamp == 103)
        #expect(inbox.offer(.capture(.region, nil, 5, 8, 150)))
        inbox.cancelPendingLocalRegion(epoch: 4, focus: 8, at: 151)
        inbox.cancelPendingLocalRegion(epoch: 5, focus: 7, at: 151)
        inbox.cancelPendingLocalRegion(epoch: 5, focus: 8, at: 149)
        #expect(inbox.take().capture?.timestamp == 150)
        let source = SourceWorkToken(origin: .init(), frame: .init())
        #expect(inbox.offer(.capture(.region, source, 4, 7, 200)))
        inbox.cancelPendingLocalRegion(epoch: 4, focus: 7, at: 201)
        #expect(inbox.take().capture?.source == source)
        #expect(inbox.offer(.capture(.fullScreen, nil, 4, 7, 300)))
        inbox.cancelPendingLocalRegion(epoch: 4, focus: 7, at: 301)
        #expect(inbox.take().capture?.kind == .fullScreen)
    }

    @Test func screenshotRedeliveryAndOldUpCannotStartOrReleaseAnotherCapture() {
        var held = NativeScreenshotPresses()
        let local = InputOriginEvidence(processID: 0, stateID: 1)
        func edge(_ timestamp: UInt64, down: Bool = true, repeated: Bool = false) -> ScreenshotDecision {
            held.handle(key: 21, evidence: local, source: nil, isDown: down, isRepeat: repeated,
                        allowsCapture: true, timestamp: timestamp)
        }
        #expect(edge(10) == .capture)
        #expect(edge(10) == .suppress)
        #expect(edge(20) == .capture)
        #expect(edge(15, down: false) == .suppress)
        #expect(edge(16) == .suppress)
        #expect(edge(22, repeated: true) == .suppress)
        #expect(!held.isEmpty)
        #expect(edge(23, down: false) == .suppress)
        #expect(held.isEmpty)
        #expect(edge(20) == .suppress)
        #expect(held.isEmpty)
        #expect(held.handle(key: 21, evidence: local, source: nil, isDown: true, isRepeat: false,
                            allowsCapture: false, timestamp: 20) == .passThrough)
        #expect(edge(30) == .capture)
        #expect(edge(30, down: false) == .suppress)
        #expect(held.isEmpty)
        let remote = InputOriginEvidence(processID: 99, stateID: 2)
        let token = SourceWorkToken(origin: .init(), frame: .init())
        #expect(held.handle(key: 21, evidence: remote, source: token, isDown: true, isRepeat: false,
                            allowsCapture: true, timestamp: 30) == .capture)
        #expect(held.handle(key: 21, evidence: remote, source: token, isDown: false, isRepeat: false,
                            allowsCapture: true, timestamp: 31) == .suppress)
        #expect(held.isEmpty)
    }

    @Test(arguments: [InputBackend.eventTap, .deviceHID])
    func escapeBeforeDeliveryCancelsOnlyTheQueuedLocalSelection(backend: InputBackend) async throws {
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        let version = board.changeCount
        let stamp = DispatchTime.now().uptimeNanoseconds
        let driver = DeliveryDriver()
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true },
            captureDirectory: FileManager.default.temporaryDirectory, deliveryUptime: { stamp + 10 })
        defer { manager.stop() }
        var (policy, input) = configure(manager)
        input.backend = backend
        manager.applyRuntimePolicy(policy.transition(input), windowsKey: .option, printScreen: .snipping, hardwareFlags: [])
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 21, keyDown: true))
        let escape = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        for event in [key, escape] {
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.eventSourceStateID, value: 1)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Int32.max))
            event.timestamp = stamp
        }
        key.flags = [.maskShift, .maskCommand]
        escape.flags = []
        #expect(manager.handleNativeShortcut(.keyDown, event: key, secureInput: false) == nil)
        escape.timestamp = stamp + 1
        #expect(manager.handleNativeShortcut(.keyDown, event: escape, secureInput: false) != nil)
        key.timestamp = stamp + 2
        #expect(manager.handleNativeShortcut(.keyUp, event: key, secureInput: false) == nil)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(driver.launches == 0 && !manager.status.isBusy && board.changeCount == version)

        // Redelivering the cancelled down cannot launch a replacement job.
        key.timestamp = stamp
        #expect(manager.handleNativeShortcut(.keyDown, event: key, secureInput: false) == nil)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(driver.launches == 0 && !manager.status.isBusy && board.changeCount == version)

        // A fresh press has its own timestamp. Neither the previous Esc, a
        // different producer nor an autorepeat can cancel this request.
        key.timestamp = stamp + 3
        #expect(manager.handleNativeShortcut(.keyDown, event: key, secureInput: false) == nil)
        #expect(manager.handleNativeShortcut(.keyDown, event: escape, secureInput: false) != nil)
        escape.timestamp = stamp + 4
        escape.setIntegerValueField(.eventSourceUnixProcessID, value: 42)
        #expect(manager.handleNativeShortcut(.keyDown, event: escape, secureInput: false) != nil)
        escape.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        escape.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(manager.handleNativeShortcut(.keyDown, event: escape, secureInput: false) != nil)
        key.timestamp = stamp + 5
        #expect(manager.handleNativeShortcut(.keyUp, event: key, secureInput: false) == nil)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(driver.launches == 1 && manager.status.isBusy && board.changeCount == version)
        driver.completion?(1, .userCancelled)
    }

    enum DeliveryChange: CaseIterable, Sendable {
        case unchanged, foreground, clipboard, focusBeforeDelivery, expired
    }

    @Test(arguments: DeliveryChange.allCases)
    func realListenerRoutesOnceThenChecksScreenAndBoardAtDelivery(change: DeliveryChange) async throws {
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        let driver = DeliveryDriver()
        // Exercise the real queue and listener, but do not charge unrelated
        // MainActor tests to this request. Check both sides of the 600 ms limit.
        let stamp = DispatchTime.now().uptimeNanoseconds
        let delivery = stamp + (change == .expired ? 600_000_000 : 599_999_999)
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true },
                                        captureDirectory: FileManager.default.temporaryDirectory,
                                        deliveryUptime: { delivery })
        defer { manager.stop() }
        var (policy, input) = configure(manager)
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 21, keyDown: true))
        event.timestamp = stamp
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.eventSourceStateID, value: 1)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(Int32.max))
        event.flags = [.maskShift, .maskCommand]
        #expect(manager.handleNativeShortcut(.keyDown, event: event, secureInput: false) == nil)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(manager.handleNativeShortcut(.keyDown, event: event, secureInput: false) == nil)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        #expect(manager.handleNativeShortcut(.keyUp, event: event, secureInput: false) == nil)
        if change == .focusBeforeDelivery { manager.focusChanged() }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        if change == .focusBeforeDelivery || change == .expired {
            #expect(driver.launches == 0 && driver.url == nil)
            #expect(!manager.status.isBusy && manager.status.issue != nil)
            return
        }
        #expect(driver.launches == 1)
        let url = try #require(driver.url); defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try png()
        try bytes.write(to: url)
        if change == .foreground {
            input.foreground = .init(processID: 88, bundleID: "fixture.second", mode: .macOS)
            manager.applyRuntimePolicy(policy.transition(input), windowsKey: .option, printScreen: .snipping, hardwareFlags: [])
        } else if change == .clipboard { board.clearContents(); board.setString("new fixture", forType: .string) }
        let before = board.changeCount
        driver.completion?(0, nil)
        driver.completion?(0, nil) // An ill-behaved driver must not replay the same completion.
        for _ in 0..<500 where manager.status.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!manager.status.isBusy && !FileManager.default.fileExists(atPath: url.path))
        if change == .unchanged { #expect(board.data(forType: .init("public.png")) == bytes) }
        else { #expect(board.changeCount == before && manager.status.issue != nil) }
        if change == .clipboard { #expect(board.string(forType: .string) == "new fixture") }
    }

    @Test func stopBeforeSaveDoesNotPublishALateImage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        let before = board.changeCount
        let driver = DeliveryDriver()
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true }, captureDirectory: folder)
        _ = configure(manager); manager.requestCapture(.fullScreenSave)
        let url = try #require(driver.url)
        manager.stop()
        try png().write(to: url); driver.completion?(0, nil)
        for _ in 0..<500 where manager.status.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.isEmpty && board.changeCount == before)
    }

    @Test func cleanupReceiptDoesNotFollowAPublishedOrReplacedFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stage = folder.appendingPathComponent("stage.png")
        let published = folder.appendingPathComponent("published.png")
        try Data([1]).write(to: stage)
        let saved = try #require(ScreenshotFileIdentity(stage))
        saved.markTemporary(at: stage)
        #expect(saved.publish(from: stage, to: published))
        saved.discardAbandoned(at: published)
        #expect(saved == ScreenshotFileIdentity(published))
        try Data([2]).write(to: stage)
        let abandoned = try #require(ScreenshotFileIdentity(stage))
        abandoned.markTemporary(at: stage)
        abandoned.discardAbandoned(at: stage)
        #expect(!FileManager.default.fileExists(atPath: stage.path))
        try Data([3]).write(to: stage)
        abandoned.discardAbandoned(at: stage)
        #expect(try Data(contentsOf: stage) == Data([3]))
    }

    @Test func previewCannotDeleteAReplacementOrPublishOverExistingFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("stage.png"), destination = folder.appendingPathComponent("exists.png")
        let bytes = try png()
        try bytes.write(to: url); try Data([7]).write(to: destination)
        let receipt = try #require(ScreenshotFileIdentity(url))
        #expect(!receipt.publish(from: url, to: destination))
        let old = try Data(contentsOf: destination)
        #expect(old == Data([7]))
        let preview = ScreenshotPreview(thumbnailPNG: bytes, sourceURL: url, ownsSourceFile: true)
        try Data([8]).write(to: url, options: .atomic)
        preview.discardTemporaryOriginal()
        let replacement = try Data(contentsOf: url)
        #expect(!preview.isCurrent && replacement == Data([8]))
    }

    @Test func anotherWriterAfterClearPreventsWritingOrRestoring() {
        var writes = 0, version = 1
        let result = ScreenshotClipboard.commit(NSPasteboardItem(), expected: 1, version: { version },
            clear: { version = 3; return 2 }, write: { _ in writes += 1; return true })
        #expect(result == .clipboardChanged && writes == 0)
    }

    @Test func clipboardFailureNeverAttemptsCompensatingOverwrite() {
        var calls = [String]()
        let result = ScreenshotClipboard.commit(NSPasteboardItem(), expected: 1, version: { calls.isEmpty ? 1 : 2 },
            clear: { calls.append("clear"); return 2 },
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
        var published: URL?
        manager.onPreviewReady = { value in published = value.sourceURL; #expect(!value.ownsSourceFile); return false }
        manager.requestCapture(.fullScreenSave); let stage = try #require(driver.url)
        let data = try png()
        try data.write(to: stage); driver.completion?(0, nil)
        for _ in 0..<500 where published == nil { try await Task.sleep(for: .milliseconds(2)) }
        let original = try #require(published)
        #expect(stage != original && !FileManager.default.fileExists(atPath: stage.path))
        let onDisk = try Data(contentsOf: original)
        #expect(onDisk == data && manager.status.issue == nil)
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
        let stamp = DispatchTime.now().uptimeNanoseconds
        let manager = ScreenshotManager(driver: driver, clipboard: board, authorization: { true },
                                        deliveryUptime: { stamp })
        defer { manager.stop() }
        _ = configure(manager)
        let pid = ProcessInfo.processInfo.processIdentifier
        let session = try #require(RemoteProcessResolver.birth(pid))
        let producer = RemoteProducer(processID: pid, identity: "uc-fixture", session: session, revision: 1,
                                      transport: .generic, confidence: .known, kind: .universalControl)
        manager.applyInputRouting(.init(producers: [producer]))
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 21, keyDown: true))
        event.timestamp = stamp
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
