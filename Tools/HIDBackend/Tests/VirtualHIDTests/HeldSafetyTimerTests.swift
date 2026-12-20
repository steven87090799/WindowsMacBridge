import Testing
import Foundation
@testable import HIDLifecycle

struct HeldSafetyTimerTests {
    @Test func cachedPhysicalStateRequiresTwoNewerNeutralReadings() {
        var evidence = HeldReleaseEvidence(down: 10)
        let observations: [UInt64] = Array(repeating: 0, count: 30) + [9, 10, 11, 0, 15, 15]
        let decisions = observations.map { evidence.confirmsRelease(neutralTimestamp: $0) }
        #expect(decisions == Array(repeating: false, count: observations.count - 1) + [true])
    }
    @Test func outstandingOutputAdvancesAnAlreadyArmedHeldOnlyDeadline() {
        let timer = HeldSafetyTimer(); defer { timer.cancel() }
        timer.schedule(after: HeldSafetyPolicy.heldDeadline, now: 100) {}
        #expect(timer.deadline == 101)
        timer.schedule(after: HeldSafetyPolicy.outstandingDeadline, now: 100.1) {}
        #expect(timer.deadline == 100.1 + HeldSafetyPolicy.outstandingDeadline, "outstanding output must shorten the existing deadline")
    }
    @Test func moreKeyEdgesNeverPostponeAnEarlierCheck() {
        let timer = HeldSafetyTimer(); defer { timer.cancel() }
        timer.schedule(after: HeldSafetyPolicy.outstandingDeadline, now: 100) {}
        for edge in 1...10 { timer.schedule(after: 1, now: 100 + Double(edge) / 100) {} }
        #expect(timer.deadline == 100.6)
    }
    @Test func neutralAndStopRemoveTheDeadline() {
        let timer = HeldSafetyTimer()
        timer.schedule(after: 0.6, now: 100) {}
        timer.schedule(after: nil, now: 100.1) {}
        #expect(timer.deadline == nil)
        timer.schedule(after: 1, now: 101) {}
        #expect(timer.deadline == 102)
        timer.cancel()
        #expect(timer.deadline == nil)
    }

    @Test func shortenedTimerIgnoresOldDeliveryAndCanRearmFromItsCallback() throws {
        let owner = HeldSafetyTimer()
        defer { owner.cancel() }
        var calls: [String] = []
        owner.schedule(after: 10, now: 0) { calls.append("old") }
        let old = try #require(owner.timer)
        owner.schedule(after: 1, now: 1) { [weak owner] in
            calls.append("current")
            #expect(owner?.deadline == nil)
            owner?.schedule(after: 2, now: 2) { calls.append("rearmed") }
        }
        let current = try #require(owner.timer)
        #expect(!old.isValid && current !== old)
        old.fire()
        #expect(calls.isEmpty && owner.deadline == 2)
        current.fire()
        #expect(calls == ["current"] && owner.deadline == 4)
        let rearmed = try #require(owner.timer)
        current.fire()
        #expect(owner.timer === rearmed)
        rearmed.fire()
        #expect(calls == ["current", "rearmed"] && owner.deadline == nil && owner.timer == nil)
    }

    @Test func outstandingTimerCannotKeepTheCaptureOwnerAlive() throws {
        var owner: HeldSafetyTimer? = HeldSafetyTimer()
        var calls = 0
        owner?.schedule(after: 1) { calls += 1 }
        let outstanding = try #require(owner?.timer)
        owner = nil
        #expect(!outstanding.isValid)
        outstanding.fire()
        #expect(calls == 0)
    }
}
