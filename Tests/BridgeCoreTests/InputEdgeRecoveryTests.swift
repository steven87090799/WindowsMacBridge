import Testing
@testable import BridgeCore

struct InputEdgeRecoveryTests {
    @Test func timestampRetiresTheOldPairButRejectsDuplicateAndLateEvents() {
        var p = KeyboardEventProcessor()
        p.configure(context: .init(processID: 123, bundleID: "fixture", mode: .macOS), enabled: true, layoutSupported: true)
        p.reconcileNeutralHardware()
        _ = p.process(.init(.flagsChanged, keyCode: 59, modifiers: .control, modifierSide: .leftControl, modifierDown: true))
        var event = KeyboardEvent(.down, keyCode: 8, modifiers: .control)
        event.timestamp = 10
        let down = p.process(event)
        #expect(p.process(event) == .suppress)
        event.timestamp = 20
        var retired = 0
        let second = p.process(event) { key, flags, pid in
            #expect(key == 8 && flags == .command && pid == 123)
            retired += 1
        }
        #expect(retired == 1 && second == down)
        event.phase = .up; event.timestamp = 15
        #expect(p.process(event) == .suppress && p.activePressCount == 1)
        event.timestamp = 30
        #expect(p.process(event) == down && p.activePressCount == 0)
    }
    @Test func semanticChangeOnSameNeutralStreamAppliesFirstShortcut() {
        var router = RemoteSourceRouter()
        var config = SourceTranslationConfiguration()
        config.context = .init(processID: 1, bundleID: "com.apple.TextEdit", mode: .macOS)
        config.enabled = true; config.layoutSupported = true
        let evidence = InputOriginEvidence(processID: 42, stateID: 123)
        let automatic = RemoteProducer(processID: 42, identity: "remote", session: 1, revision: 1,
            transport: .googleRemoteDesktop, confidence: .known, semantics: .automatic, independentFlags: true)
        router.update(.init(producers: [automatic]), configuration: config)
        _ = router.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
            modifierSide: .leftControl, modifierDown: true), evidence: evidence)
        _ = router.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence)
        _ = router.process(.init(.up, keyCode: 8, modifiers: .control), evidence: evidence)
        _ = router.process(.init(.flagsChanged, keyCode: 59, modifiers: [],
            modifierSide: .leftControl, modifierDown: false), evidence: evidence)
        let windows = RemoteProducer(processID: 42, identity: "remote", session: 1, revision: 2,
            transport: .googleRemoteDesktop, confidence: .known, semantics: .windows, independentFlags: true)
        router.update(.init(producers: [windows]), configuration: config)
        _ = router.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
            modifierSide: .leftControl, modifierDown: true), evidence: evidence)
        let result = router.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence).decision
        #expect(result == .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
    }

    @Test func missedKeyUpThenFreshDownDoesNotReuseOldPress() {
        var processor = KeyboardEventProcessor()
        processor.configure(context: .init(processID: 10, bundleID: "test", mode: .macOS), enabled: true, layoutSupported: true)
        processor.reconcileNeutralHardware()
        _ = processor.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
            modifierSide: .leftControl, modifierDown: true))
        let first = processor.process(.init(.down, keyCode: 8, modifiers: .control))
        let secondPhysicalDown = processor.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: false))
        #expect(first == .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
        #expect(secondPhysicalDown == .suppress)
        #expect(processor.activePressCount == 1)
        _ = processor.process(.init(.up, keyCode: 8, modifiers: .control))
        #expect(processor.activePressCount == 0)
        let nextChord = processor.process(.init(.down, keyCode: 8, modifiers: .control))
        #expect(nextChord == first)
        _ = processor.process(.init(.up, keyCode: 8, modifiers: .control))
    }

    @Test func missingControlDownThenControlFirstReleaseRecoversBeforeNextChord() {
        var processor = KeyboardEventProcessor()
        processor.configure(context: .init(processID: 10, bundleID: "test", mode: .terminal), enabled: true, layoutSupported: true)
        processor.reconcileNeutralHardware()
        // First Ctrl down edge was lost. C arrives with aggregate Control asserted.
        _ = processor.process(.init(.down, keyCode: 8, modifiers: .control))
        _ = processor.process(.init(.flagsChanged, keyCode: 59, modifiers: [],
            modifierSide: .leftControl, modifierDown: false))
        _ = processor.process(.init(.up, keyCode: 8, modifiers: []))
        _ = processor.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
            modifierSide: .leftControl, modifierDown: true))
        let next = processor.process(.init(.down, keyCode: 8, modifiers: .control))
        #expect(next == .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
        _ = processor.process(.init(.up, keyCode: 8, modifiers: .control))
        _ = processor.process(.init(.flagsChanged, keyCode: 59, modifiers: [],
            modifierSide: .leftControl, modifierDown: false))
    }

}
