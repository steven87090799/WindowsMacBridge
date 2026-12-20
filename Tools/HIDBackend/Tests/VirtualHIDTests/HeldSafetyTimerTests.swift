import Testing
import HIDLifecycle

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
}
