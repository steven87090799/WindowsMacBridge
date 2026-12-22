import Testing
@testable import BridgeCore

/// All times are synthetic monotonic event timestamps. No event is posted.
struct ShortcutRedeliveryTests {
    private func key(_ phase: KeyPhase, _ code: UInt16, _ stamp: UInt64,
                     flags: Modifiers = .control, repeating: Bool = false) -> KeyboardEvent {
        var event = KeyboardEvent(phase, keyCode: code, modifiers: flags, isRepeat: repeating)
        event.timestamp = stamp
        return event
    }

    private func google() -> RemoteSourceRouter {
        var router = RemoteSourceRouter(), config = SourceTranslationConfiguration()
        config.context = .init(processID: 77, bundleID: "com.apple.TextEdit", mode: .macOS)
        config.enabled = true; config.layoutSupported = true
        let producer = RemoteProducer(processID: 42, identity: "host", session: 1, revision: 1,
                                      transport: .googleRemoteDesktop, confidence: .known, independentFlags: true)
        router.update(.init(producers: [producer]), configuration: config)
        return router
    }

    @Test func completedGoogleCopyCannotReplayOrClearTheNextPaste() {
        var router = google()
        let stream = InputOriginEvidence(processID: 42, stateID: 2)
        let copy = key(.down, 8, 100)
        let release = key(.up, 8, 120, flags: [])
        #expect(router.process(copy, evidence: stream, now: 1).decision ==
            .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
        _ = router.process(release, evidence: stream, now: 2)
        let paste = router.process(key(.down, 9, 130), evidence: stream, now: 3)
        #expect(paste.decision == .rewrite(keyCode: 9, modifiers: .command, ruleID: "windows.paste"))
        #expect(router.process(copy, evidence: stream, now: 4).decision == .suppress)
        #expect(router.process(release, evidence: stream, now: 5).decision == .suppress)
        #expect(router.process(key(.down, 8, 110, flags: [], repeating: true), evidence: stream, now: 6).decision == .suppress)
        #expect(router.translatedCount == 2)
        #expect(router.nextExpiry == 63)
        #expect(router.pointerModifiers(for: stream, now: 7) == .control)
        #expect(router.process(key(.down, 9, 140, repeating: true), evidence: stream, now: 8).decision == paste.decision)
        _ = router.process(key(.up, 9, 150), evidence: stream, now: 9)
        #expect(router.process(key(.down, 8, 160), evidence: stream, now: 10).decision ==
            .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
    }

    @Test func finderActionCannotBeRepeatedByRedeliveringAFinishedPair() {
        var processor = KeyboardEventProcessor()
        processor.configure(context: .init(processID: 77, bundleID: "com.apple.finder", mode: .macOS),
                            enabled: true, layoutSupported: true, finderEnabled: true)
        processor.reconcileNeutralHardware()
        processor.reconcileIndependentSourceFlags(.control)
        let cut = key(.down, 7, 100)
        let first = processor.process(cut)
        guard case .action(.finder(.cut), _) = first else { Issue.record("Expected file cut"); return }
        #expect(processor.process(key(.up, 7, 110)) == .suppress)
        #expect(processor.process(cut) == .suppress)
        #expect(processor.activePressCount == 0)
        #expect(processor.process(key(.down, 7, 111)) == first)
        #expect(processor.process(key(.up, 7, 112)) == .suppress)
    }

    @Test func missingUpCannotRearmTheSameDatedPressAtTheRemoteDeadline() {
        var router = google()
        let stream = InputOriginEvidence(processID: 42, stateID: 2)
        let copy = key(.down, 8, 100)
        let first = router.process(copy, evidence: stream, now: 1)
        var releases = [UInt16]()
        let delayed = router.process(copy, evidence: stream, now: 61) { code, _, _ in releases.append(code) }
        #expect(delayed.decision == .suppress && releases == [8])
        #expect(router.nextExpiry == nil && router.translatedCount == 1)
        #expect(router.process(key(.up, 8, 101), evidence: stream, now: 62).decision == .suppress)
        #expect(router.process(key(.down, 8, 102), evidence: stream, now: 63).decision == first.decision)
        #expect(router.translatedCount == 2 && router.nextExpiry == 123)
    }

    @Test func ordinaryKeysAndNativeCommandsDoNotCreateAReplayFilter() {
        var processor = KeyboardEventProcessor()
        processor.configure(context: .init(processID: 77, mode: .macOS), enabled: true, layoutSupported: true)
        processor.reconcileNeutralHardware()
        for flags: Modifiers in [[], .command] {
            for _ in 0..<2 {
                #expect(processor.processIndependentSource(key(.down, 8, 100, flags: flags)) == .passThrough)
                #expect(processor.processIndependentSource(key(.up, 8, 101, flags: flags)) == .passThrough)
            }
        }
        #expect(processor.translatedCount == 0 && processor.activePressCount == 0)
    }

    @Test func independentStreamsNativeKeysAndUndatedPressesAreNotDeduplicated() {
        var router = google()
        let first = InputOriginEvidence(processID: 42, stateID: 2)
        let second = InputOriginEvidence(processID: 42, stateID: 3)
        let expected = EventDecision.rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy")
        for stream in [first, second] {
            #expect(router.process(key(.down, 8, 10), evidence: stream, now: 1).decision == expected)
            #expect(router.process(key(.up, 8, 10), evidence: stream, now: 2).decision == expected)
        }
        for phase: KeyPhase in [.down, .up] {
            #expect(router.process(key(phase, 8, 10, flags: .command), evidence: first, now: 3).decision == .passThrough)
        }
        for _ in 0..<2 {
            #expect(router.process(key(.down, 8, 0), evidence: first, now: 4).decision == expected)
            #expect(router.process(key(.up, 8, 0), evidence: first, now: 5).decision == expected)
        }
    }
}
