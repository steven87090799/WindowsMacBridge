import AppKit
import Testing
import BridgeCore
@testable import BridgePlatform

@MainActor private final class DeferredClipboardSystemOpener: SystemApplicationOpening {
    private var continuation: CheckedContinuation<SystemApplicationActivation?, Never>?
    var ready: Bool { continuation != nil }
    func open(bundleID: String) async throws -> SystemApplicationActivation? {
        await withCheckedContinuation { continuation = $0 }
    }
    func finish() { continuation?.resume(returning: nil); continuation = nil }
}

private actor DeferredClipboardFinderFocus {
    private var continuation: CheckedContinuation<FinderFocus, Never>?
    var ready: Bool { continuation != nil }
    func read() async -> FinderFocus {
        await withCheckedContinuation { continuation = $0 }
    }
    func finish(_ focus: FinderFocus) { continuation?.resume(returning: focus); continuation = nil }
}

private actor ClipboardFinderFocusSequence {
    private var values: [FinderFocus]
    init(_ values: [FinderFocus]) { self.values = values }
    func read() -> FinderFocus { values.isEmpty ? .unknown : values.removeFirst() }
}

private final class ClipboardDeadlineClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double = 0
    func read() -> Double { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ time: Double) { lock.lock(); value = time; lock.unlock() }
    func expire() { set(1) }
}

/// Private pasteboards and injected emitters keep file-move tests away from
/// the user's clipboard, Finder windows, files and global keyboard stream.
@MainActor struct FinderClipboardReliabilityTests {
    private let context = ApplicationContext(processID: 123, bundleID: "com.apple.finder", mode: .macOS)
    private func wait(_ dispatcher: ShortcutActionDispatcher) async throws {
        for _ in 0..<500 where dispatcher.hasPendingWork { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!dispatcher.hasPendingWork)
    }

    @Test func expiredCutAndPasteCannotPasteThePreviousClipboard() async throws {
        let clock = ClipboardDeadlineClock(), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { clock.read() },
            keyEmitter: { key, flags, _ in #expect(key == 9); output.append(flags); return true },
            finderPasteboard: { board }, finderFocus: { _ in Issue.record("Expired work must not query Finder"); return .unknown })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        #expect(dispatcher.submit(.finder(.paste), context: context))
        clock.expire()
        try await wait(dispatcher)
        #expect(output.isEmpty && !dispatcher.hasPendingFinderCut)
    }

    @Test func pasteDoesNotWaitForAnUnrelatedSystemAppToLaunch() async throws {
        let opener = DeferredClipboardSystemOpener()
        var output: [Modifiers] = []
        let board = NSPasteboard.withUniqueName()
        defer { opener.finish(); board.releaseGlobally() }
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            systemOpener: opener, keyEmitter: { key, flags, _ in
                #expect(key == 9); output.append(flags); return true
            }, finderPasteboard: { board })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.system(.openSettings), context: context))
        for _ in 0..<500 where !opener.ready { try await Task.sleep(for: .milliseconds(2)) }
        #expect(opener.ready)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        for _ in 0..<500 where output.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(output == [.command])
        #expect(opener.ready, "Paste must complete before the unrelated launch finishes")
        opener.finish()
        try await wait(dispatcher)
    }

    @Test(arguments: [false, true])
    func focusLookupThatOutlastsPasteDeadlineNeverPastes(cancelled: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let focus = DeferredClipboardFinderFocus(), clock = ClipboardDeadlineClock()
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { clock.read() },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 { board.declareTypes([.fileURL], owner: nil); board.setString("file:///wmb-private-test-fixture", forType: .fileURL) }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in await focus.read() },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        for _ in 0..<500 { if await focus.ready { break }; try await Task.sleep(for: .milliseconds(2)) }
        await focus.finish(.files)
        try await wait(dispatcher)
        #expect(dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        for _ in 0..<500 { if await focus.ready { break }; try await Task.sleep(for: .milliseconds(2)) }
        #expect(await focus.ready)
        clock.expire()
        if cancelled { dispatcher.cancelPending(disable: true) }
        await focus.finish(.folder)
        try await wait(dispatcher)
        #expect(output == [.command])
        #expect(!dispatcher.hasPendingFinderCut)
    }

    @Test func synchronousCopyRevokesACutStillWaitingForFinderFocus() async throws {
        let focus = DeferredClipboardFinderFocus()
        var output: [Modifiers] = []
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { _, flags, _ in output.append(flags); return true },
            finderPasteboard: { board }, finderFocus: { _ in await focus.read() },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        for _ in 0..<500 { if await focus.ready { break }; try await Task.sleep(for: .milliseconds(2)) }
        #expect(await focus.ready)
        #expect(dispatcher.hasPendingFinderCut)
        dispatcher.observeNativeCopy()
        await focus.finish(.files)
        try await wait(dispatcher)
        #expect(output.isEmpty, "An older cut must not overwrite a later native copy")
        #expect(!dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(output == [.command])
    }

    @Test(arguments: [[], ["/different"], ["/one", "/two"], ["/one", "/one"]])
    func foreignOrIncompleteClipboardCannotMove(selection: [String]) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 {
                    board.declareTypes([.fileURL], owner: nil)
                    board.setString("file:///one", forType: .fileURL)
                }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { selection.map { URL(fileURLWithPath: $0) } })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        #expect(!dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(output == [.command, .command])
    }

    @Test func multipleURLsMustMatchExactlyRegardlessOfOrder() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 {
                    board.clearContents()
                    let items = ["/two", "/one"].map { path in
                        let item = NSPasteboardItem()
                        item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
                        return item
                    }
                    #expect(board.writeObjects(items))
                }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { [URL(fileURLWithPath: "/one"), URL(fileURLWithPath: "/two")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        #expect(dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(output == [.command, [.command, .option]])
    }

    @Test(arguments: [FinderFocus.files, .folder])
    func acknowledgedFileCutMovesOnceAndLaterPasteCopiesNormally(focus: FinderFocus) async throws {
        var output: [(UInt16, Modifiers)] = []
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in
                output.append((key, flags))
                if key == 8 {
                    board.declareTypes([.fileURL], owner: nil); board.setString("file:///wmb-private-test-fixture", forType: .fileURL)
                }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in focus },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        #expect(dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(!dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(output.map(\.0) == [8, 9, 9])
        #expect(output.map(\.1) == [.command, [.command, .option], .command])
    }

    @Test(arguments: [FinderFocus.folder, .text, .unknown])
    func pasteRetriesTransientFinderFocusWithoutGuessingTheDestination(destination: FinderFocus) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let focus = ClipboardFinderFocusSequence([.files, .unknown, destination, destination])
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 { board.declareTypes([.fileURL], owner: nil); board.setString("file:///wmb-private-test-fixture", forType: .fileURL) }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in await focus.read() },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        #expect(dispatcher.hasPendingFinderCut)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        let paste: Modifiers = destination == .folder ? [.command, .option] : .command
        #expect(output == (destination == .unknown ? [.command] : [.command, paste]))
        #expect(!dispatcher.hasPendingFinderCut)
    }

    @Test(arguments: [FinderFocus.text, .files, .unknown, .folder])
    func moveRechecksTheDestinationAfterReadingPromisedFiles(finalFocus: FinderFocus) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        // No notification arrives. Only a second target read can catch a
        // change between the initial paste lookup and the end of the URL read.
        let focus = ClipboardFinderFocusSequence([.files, .folder, finalFocus])
        var output: [Shortcut] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in
                output.append(.init(keyCode: key, modifiers: flags))
                if key == 8 {
                    board.declareTypes([.fileURL], owner: nil)
                    board.setString("file:///one", forType: .fileURL)
                }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in await focus.read() },
            finderSelection: { [URL(fileURLWithPath: "/one")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        try #require(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        try #require(dispatcher.hasPendingFinderCut)
        try #require(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        var expected = [Shortcut(keyCode: 8, modifiers: .command)]
        if finalFocus == .folder { expected.append(.init(keyCode: 9, modifiers: [.command, .option])) }
        #expect(output == expected)
        #expect(!dispatcher.hasPendingFinderCut)
    }

    @Test(arguments: [299.999, 300.0])
    func moveTicketCanExpireDuringFinalTargetCheck(completionTime: Double) async throws {
        let board = NSPasteboard.withUniqueName(), clock = ClipboardDeadlineClock()
        defer { board.releaseGlobally() }
        let focus = ClipboardFinderFocusSequence([.files, .folder, .folder])
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { clock.read() },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 {
                    board.declareTypes([.fileURL], owner: nil)
                    board.setString("file:///one", forType: .fileURL)
                }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in
                let result = await focus.read()
                if result == .folder {
                    if clock.read() == 299.8 { clock.set(299.9) }
                    else { clock.set(completionTime) }
                }
                return result
            }, finderSelection: { [URL(fileURLWithPath: "/one")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        try #require(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        try #require(dispatcher.hasPendingFinderCut)
        clock.set(299.8)
        try #require(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(clock.read() == completionTime)
        #expect(output == (completionTime < 300 ? [.command, [.option, .command]] : [.command]))
        #expect(!dispatcher.hasPendingFinderCut)
    }

    @Test(arguments: [false, true])
    func anAlreadySentCutCanFinishAcknowledgingCopyAfterItsDispatchDeadline(cancelled: Bool) async throws {
        let board = NSPasteboard.withUniqueName(), clock = ClipboardDeadlineClock()
        defer { board.releaseGlobally() }
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { clock.read() },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 {
                    board.declareTypes([.fileURL], owner: nil); board.setString("file:///wmb-private-test-fixture", forType: .fileURL)
                    clock.expire()
                }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        for _ in 0..<500 where output.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(output == [.command])
        if cancelled { dispatcher.cancelPending() }
        try await wait(dispatcher)
        #expect(dispatcher.hasPendingFinderCut == !cancelled)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect(output == [.command, cancelled ? .command : [.command, .option]])
    }

    @Test(arguments: [false, true])
    func failedOrCancelledCutDoesNotLeaveAPendingMove(cancelled: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var emitted = false
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { _, _, _ in emitted = true; return false },
            finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        if cancelled { dispatcher.cancelPending(disable: true) }
        try await wait(dispatcher)
        #expect(emitted == !cancelled)
        #expect(!dispatcher.hasPendingFinderCut)
    }

    @Test func onlyTheStillValidCutSourceCanMoveFiles() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let origin = SourceWorkGate()
        let remote = SourceWorkToken(origin: origin, frame: .init())
        let otherStream = SourceWorkToken(origin: origin, frame: .init())
        var output: [Modifiers] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in
                output.append(flags)
                if key == 8 { board.declareTypes([.fileURL], owner: nil); board.setString("file:///wmb-private-test-fixture", forType: .fileURL) }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { [URL(fileURLWithPath: "/wmb-private-test-fixture")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        func pasteAfterCut(from cutter: SourceWorkToken?, by paster: SourceWorkToken?,
                           after change: () -> Void = {}) async throws {
            #expect(dispatcher.submit(.finder(.cut), context: context, source: cutter))
            try await wait(dispatcher)
            #expect(dispatcher.hasPendingFinderCut)
            change()
            #expect(dispatcher.submit(.finder(.paste), context: context, source: paster))
            try await wait(dispatcher)
        }
        try await pasteAfterCut(from: remote, by: remote)
        #expect(output.last == [.option, .command])
        try await pasteAfterCut(from: remote, by: otherStream)
        #expect(output.last == .command)
        #expect(dispatcher.submit(.finder(.paste), context: context, source: remote))
        try await wait(dispatcher)
        #expect(output.last == [.option, .command])
        try await pasteAfterCut(from: nil, by: remote)
        #expect(output.last == .command)
        try await pasteAfterCut(from: nil, by: nil) { dispatcher.cancelLocalPending() }
        #expect(output.last == .command && !dispatcher.hasPendingFinderCut)
        try await pasteAfterCut(from: remote, by: nil) { origin.invalidate() }
        #expect(output.last == .command && !dispatcher.hasPendingFinderCut)
        #expect(output.count == 9, "Only the cut was emitted for each invalidated source")
    }

    @Test(arguments: [false, true])
    func copyOrClipboardWriteWhileAwaitingPasteInvalidatesTheTicket(copy: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let focus = DeferredClipboardFinderFocus()
        var output: [UInt16] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, _, _ in
                output.append(key)
                if key == 8 { board.declareTypes([.fileURL], owner: nil); board.setString("file:///one", forType: .fileURL) }
                return true
            }, finderPasteboard: { board }, finderFocus: { _ in await focus.read() },
            finderSelection: { [URL(fileURLWithPath: "/one")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        for _ in 0..<500 { if await focus.ready { break }; try await Task.sleep(for: .milliseconds(2)) }
        await focus.finish(.files); try await wait(dispatcher)
        #expect(dispatcher.submit(.finder(.paste), context: context))
        for _ in 0..<500 { if await focus.ready { break }; try await Task.sleep(for: .milliseconds(2)) }
        #expect(await focus.ready)
        if copy { dispatcher.observeNativeCopy() } else { board.clearContents() }
        await focus.finish(.folder); try await wait(dispatcher)
        #expect(output == [8] && !dispatcher.hasPendingFinderCut)
    }

    @Test(arguments: [3, 4, 5])
    func changedBoardBeforeOrAfterMoveDigestCheckCancelsPaste(at check: Int) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var output: [UInt16] = []
        // Paste checks the request on dequeue, after focus, before the
        // background digest read, before rechecking the destination and
        // again inside emit before posting.
        var checks: Int?
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in
            if let count = checks {
                checks = count + 1
                if checks == check {
                    board.declareTypes([.fileURL], owner: nil)
                    board.setString("file:///two", forType: .fileURL)
                }
            }
            return true
        }, clock: { 0 }, keyEmitter: { key, _, _ in
            output.append(key)
            if key == 8 {
                board.declareTypes([.fileURL], owner: nil)
                board.setString("file:///one", forType: .fileURL)
            }
            return true
        }, finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { [URL(fileURLWithPath: "/one")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        try await wait(dispatcher)
        #expect(dispatcher.hasPendingFinderCut)
        checks = 0
        #expect(dispatcher.submit(.finder(.paste), context: context))
        try await wait(dispatcher)
        #expect((checks ?? 0) >= check)
        #expect(output == [8] && !dispatcher.hasPendingFinderCut)
    }

    @Test func deleteSubmittedBeforeCopyAcknowledgementRetiresOnlyOlderCut() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var output: [UInt16] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, _, _ in output.append(key); return true },
            finderPasteboard: { board }, finderFocus: { _ in .files },
            finderSelection: { [URL(fileURLWithPath: "/one")] })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.cut), context: context))
        for _ in 0..<500 where output.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(dispatcher.submit(.finder(.trash), context: context))
        #expect(!dispatcher.hasPendingFinderCut)
        board.declareTypes([.fileURL], owner: nil); board.setString("file:///one", forType: .fileURL)
        try await wait(dispatcher)
        #expect(output == [8, 51] && !dispatcher.hasPendingFinderCut)
    }

    @Test(arguments: [FinderFocus.text, .files, .unknown])
    func ctrlDRespectsTheOriginalTrigger(focus: FinderFocus) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var output: [Shortcut] = []
        let dispatcher = ShortcutActionDispatcher(marker: 1, authorization: { _ in true }, clock: { 0 },
            keyEmitter: { key, flags, _ in output.append(.init(keyCode: key, modifiers: flags)); return true },
            finderPasteboard: { board }, finderFocus: { _ in focus })
        dispatcher.update(context: context, enabled: true, finderEnabled: true)
        #expect(dispatcher.submit(.finder(.trash), context: context, ruleID: "finder.deleteCtrlD"))
        try await wait(dispatcher)
        let expected: [Shortcut] = focus == .text ? [.init(keyCode: 2, modifiers: .control)] :
            focus == .files ? [.init(keyCode: 51, modifiers: .command)] : []
        #expect(output == expected)
    }
}
