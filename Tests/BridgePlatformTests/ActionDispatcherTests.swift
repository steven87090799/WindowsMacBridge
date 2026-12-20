import ApplicationServices
import Foundation
import Testing
import BridgeCore
@testable import BridgePlatform

@MainActor struct ActionDispatcherTests {
    @Test func boundedMailboxAndStopRejectAdditionalActions() {
        // No real PID; queued jobs fail foreground validation without AX, clipboard or output.
        let context = ApplicationContext(processID: .max, bundleID: "test.invalid", mode: .macOS)
        let dispatcher = ShortcutActionDispatcher(marker: 123)
        #expect(dispatcher.update(context: context, enabled: true))
        for _ in 0..<16 { #expect(dispatcher.submit(.system(.openFinder), context: context)) }
        #expect(!dispatcher.submit(.system(.openFinder), context: context))
        dispatcher.cancelPending(disable: true)
        #expect(!dispatcher.submit(.system(.openFinder), context: context))
    }
    @Test func staleContextAndDisabledFinderAreRejectedBeforeQueueing() {
        let context = ApplicationContext(processID: .max, bundleID: "test.invalid", mode: .macOS)
        let dispatcher = ShortcutActionDispatcher(marker: 123)
        #expect(dispatcher.update(context: context, enabled: true, finderEnabled: false))
        #expect(!dispatcher.submit(.finder(.cut), context: context))
        #expect(!dispatcher.submit(.system(.openFinder), context: .init()))
    }

    @Test func windowCloseWithoutObservedTargetDoesNotWaitForADifferentWindow() {
        let context = ApplicationContext(processID: .max, bundleID: "test.invalid", mode: .macOS)
        let dispatcher = ShortcutActionDispatcher(marker: 123)
        #expect(dispatcher.update(context: context, enabled: true))
        #expect(!dispatcher.submit(.window(.close), context: context))
        #expect(!dispatcher.hasPendingWork)
    }

    @Test func finderIdentityIncludesDirectoryFocusAndTheEntireSelection() {
        let element = AXUIElementCreateApplication(.max)
        func snapshot(_ folder: UInt8, _ selection: [UInt8], _ focus: FinderFocus = .files) -> FinderActionTarget {
            .init(focus: focus, element: element, document: Data([folder]), selection: Set(selection.map { Data([$0]) }))
        }
        let before = snapshot(1, [1, 2])
        #expect(before.matches(snapshot(1, [2, 1])))
        #expect(!before.matches(snapshot(2, [1, 2])))
        #expect(!before.matches(snapshot(1, [1, 3])))
        #expect(!before.matches(snapshot(1, [1, 2], .text)))
    }

    @Test func finderActionsAreBoundToTheOriginalWindowBeforeTheyEnterTheQueue() async {
        let context = ApplicationContext(processID: .max, bundleID: "com.apple.finder", mode: .macOS)
        let dispatcher = ShortcutActionDispatcher(marker: 123, authorization: { _ in
            Issue.record("Stale work reached the authorization or emission path")
            return false
        })
        let window = AXUIElementCreateApplication(.max)
        let finder = FinderActionTarget(focus: .files, element: window, document: Data([1]), selection: [Data([2])])
        var focusEvents = 0
        dispatcher.onFocusChange = { focusEvents += 1 }
        #expect(dispatcher.update(context: context, enabled: true, finderEnabled: true))
        #expect(!dispatcher.submit(.finder(.trash), context: context))
        dispatcher.updateFocusedWindow(.init(processID: context.processID, window: window, finder: finder))
        #expect(focusEvents == 0)
        #expect(dispatcher.submit(.finder(.trash), context: context))
        #expect(dispatcher.submit(.finder(.cut), context: context))
        #expect(dispatcher.submit(.finder(.paste), context: context))
        dispatcher.updateFocusedWindow(nil)
        dispatcher.updateFocusedWindow(.init(processID: context.processID, window: window, finder: finder))
        for _ in 0..<100 where dispatcher.hasPendingWork { await Task.yield() }
        #expect(focusEvents == 1)
        #expect(!dispatcher.hasPendingWork && !dispatcher.hasPendingFinderCut)
        #expect(dispatcher.status().contains("已取消"))
    }

    @Test func sameAppFocusChangeCancelsQueuedWindowClose() async {
        let context = ApplicationContext(processID: .max, bundleID: "test.invalid", mode: .macOS)
        let dispatcher = ShortcutActionDispatcher(marker: 123, authorization: { _ in
            Issue.record("A request for the previous window must be cancelled before authorization")
            return false
        })
        #expect(dispatcher.update(context: context, enabled: true))
        dispatcher.updateFocusedWindow(.init(processID: context.processID, window: AXUIElementCreateApplication(.max)))
        #expect(dispatcher.submit(.window(.close), context: context))
        dispatcher.updateFocusedWindow(.init(processID: context.processID, window: AXUIElementCreateApplication(.max)))
        for _ in 0..<100 where dispatcher.hasPendingWork { await Task.yield() }
        #expect(!dispatcher.hasPendingWork)
    }
}
