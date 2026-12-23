import Testing
@testable import BridgeCore

struct InputEdgeRecoveryTests {
    private func localProcessor() -> KeyboardEventProcessor {
        var p = KeyboardEventProcessor()
        p.configure(context: .init(processID: 123, bundleID: "test", mode: .macOS),
                    enabled: true, layoutSupported: true)
        p.reconcileNeutralHardware()
        _ = p.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                            modifierSide: .leftControl, modifierDown: true))
        return p
    }

    @Test(arguments: [true, false])
    func extraModifiersCannotTurnAPasteIntoMoveOrUndoIntoRedo(sendEdges: Bool) {
        for (key, extra, side, modifierKey, rule): (UInt16, Modifiers, ModifierSide, UInt16, String) in [
            (9, .option, .leftOption, 58, "windows.paste"),
            (6, .shift, .rightShift, 60, "windows.undo")
        ] {
            var p = KeyboardEventProcessor()
            let bundle = key == 9 ? "com.apple.finder" : "com.apple.TextEdit"
            p.configure(context: .init(processID: 42, bundleID: bundle, mode: .macOS),
                        enabled: true, layoutSupported: true, finderEnabled: true)
            p.reconcileNeutralHardware()
            _ = p.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                                modifierSide: .leftControl, modifierDown: true))
            var down = KeyboardEvent(.down, keyCode: key, modifiers: .control)
            down.finderMovePending = false
            let normal = EventDecision.rewrite(keyCode: key, modifiers: .command, ruleID: rule)
            #expect(p.process(down) == normal)
            let altered = Modifiers.control.union(extra)
            if sendEdges {
                _ = p.process(.init(.flagsChanged, keyCode: modifierKey, modifiers: altered,
                                    modifierSide: side, modifierDown: true))
            }
            #expect(p.process(.init(.down, keyCode: key, modifiers: altered, isRepeat: true)) == .suppress)
            if sendEdges {
                _ = p.process(.init(.flagsChanged, keyCode: modifierKey, modifiers: .control,
                                    modifierSide: side, modifierDown: false))
            }
            #expect(p.process(.init(.down, keyCode: key, modifiers: .control, isRepeat: true)) == .suppress)
            #expect(p.process(.init(.up, keyCode: key, modifiers: .control)) == normal)
            #expect(p.process(down) == normal)
            #expect(p.process(.init(.up, keyCode: key, modifiers: .control)) == normal)
            #expect(p.activePressCount == 0)
        }
    }

    @Test func staleRepeatsDoNotExtendOrReviveATranslatedPress() {
        var p = localProcessor()
        var copy = KeyboardEvent(.down, keyCode: 8, modifiers: .control)
        copy.timestamp = 10
        let expected = EventDecision.rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy")
        #expect(p.process(copy) == expected)
        copy.isRepeat = true
        #expect(p.process(copy) == .suppress)
        copy.timestamp = 30
        #expect(p.process(copy) == expected)
        #expect(p.process(copy) == .suppress)
        copy.timestamp = 20
        #expect(p.process(copy) == .suppress)
        copy.timestamp = 31
        #expect(p.process(copy) == expected)
        copy.timestamp = 32
        copy.allowsTranslation = false
        #expect(p.process(copy) == .suppress)
        copy.timestamp = 33
        copy.allowsTranslation = true
        #expect(p.process(copy) == .suppress)
        copy.phase = .up
        copy.isRepeat = false
        #expect(p.process(copy) == expected)
        #expect(p.activePressCount == 0)
    }

    @Test func addingShiftStillExtendsWordSelectionAndReversesTheSwitcher() {
        var p = localProcessor()
        let initial = p.process(.init(.down, keyCode: 123, modifiers: .control))
        #expect(initial == .rewrite(keyCode: 123, modifiers: .option, ruleID: "karabiner.32"))
        _ = p.process(.init(.flagsChanged, keyCode: 56, modifiers: [.control, .shift],
                            modifierSide: .leftShift, modifierDown: true))
        #expect(p.process(.init(.down, keyCode: 123, modifiers: [.control, .shift], isRepeat: true))
            == .rewrite(keyCode: 123, modifiers: [.option, .shift], ruleID: "karabiner.32"))
        _ = p.process(.init(.flagsChanged, keyCode: 56, modifiers: .control,
                            modifierSide: .leftShift, modifierDown: false))
        #expect(p.process(.init(.down, keyCode: 123, modifiers: .control, isRepeat: true)) == initial)
        #expect(p.process(.init(.up, keyCode: 123, modifiers: .control)) == initial)

        p.configure(context: .init(processID: 123, bundleID: "test", mode: .macOS),
                    enabled: true, layoutSupported: true, nativeAppSwitchEnabled: true)
        p.reconcileNeutralHardware()
        _ = p.process(.init(.flagsChanged, keyCode: 55, modifiers: .command,
                            modifierSide: .leftCommand, modifierDown: true))
        _ = p.process(.init(.down, keyCode: 48, modifiers: .command))
        #expect(p.process(.init(.down, keyCode: 48, modifiers: [.command, .shift], isRepeat: true))
            == .rewrite(keyCode: 48, modifiers: [.command, .shift], ruleID: "windows.nativeAppSwitch"))
        _ = p.process(.init(.up, keyCode: 48, modifiers: .command))
        #expect(p.activePressCount == 0)
    }

    @Test func lostPowerUpCannotOccupyAPressOrInvalidateTheNextShortcut() {
        var p = localProcessor()
        for phase: KeyPhase in [.down, .flagsChanged, .down] {
            #expect(p.process(.init(phase, keyCode: 127)) == .passThrough)
            #expect(p.processIndependentSource(.init(phase, keyCode: 127)) == .passThrough)
        }
        #expect(p.modifiers.aggregate == .control && p.activePressCount == 0)
        #expect(p.process(.init(.down, keyCode: 8, modifiers: .control)) ==
            .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
    }

    @Test func timeoutRetiresOnlyTheMissingTranslatedUpOnce() {
        var p = localProcessor()
        let down = KeyboardEvent(.down, keyCode: 16, modifiers: .control)
        let expected = p.process(down)
        p.trackPhysicalShortcut(key: 16, now: 10)
        var queries = [UInt16](), releases = [UInt16]()
        func sample(_ now: Double, held: Bool) {
            p.checkPhysicalShortcuts(at: now, isDown: { key in
                queries.append(key); return held
            }) { key, flags, pid in
                #expect(pid == 123 && flags == [.command, .shift])
                releases.append(key)
            }
        }
        sample(12.99, held: false)
        #expect(queries.isEmpty && p.nextPhysicalCheck == 13)
        sample(13, held: true)
        sample(16, held: false)
        #expect(releases.isEmpty && p.activePressCount == 1)
        sample(16.05, held: false)
        sample(16.11, held: true)
        #expect(releases.isEmpty)
        sample(19.12, held: false)
        sample(19.23, held: false)
        sample(40, held: false)
        #expect(queries == [16, 16, 16, 16, 16])
        #expect(releases == [6] && p.nextPhysicalCheck == nil && p.activePressCount == 0)
        #expect(p.process(.init(.down, keyCode: 16, modifiers: .control, isRepeat: true)) == .suppress)
        #expect(p.process(.init(.up, keyCode: 16)) == .suppress)
        #expect(p.process(down) == expected)
    }

    @Test func neutralModifierRecoveryDoesNotForgetAHeldLetterOrDrainTwice() {
        var p = localProcessor()
        _ = p.process(.init(.down, keyCode: 8, modifiers: .control))
        p.trackPhysicalShortcut(key: 8, now: 0)
        p.reconcileNeutralModifiers()
        #expect(p.activePressCount == 1 && !p.isAwaitingNeutral && p.modifiers.aggregate.isEmpty)
        #expect(p.process(.init(.down, keyCode: 8, isRepeat: true)) == .suppress)
        var releases = 0
        p.drainTranslatedReleases { _, _, _ in releases += 1 }
        p.invalidate()
        p.reconcileNeutralModifiers()
        #expect(p.activePressCount == 0)
        #expect(p.process(.init(.down, keyCode: 8, isRepeat: true)) == .suppress)
        p.checkPhysicalShortcuts(at: 100, isDown: { _ in false }) { _, _, _ in releases += 1 }
        #expect(p.process(.init(.up, keyCode: 8)) == .suppress)
        #expect(releases == 1 && p.activePressCount == 0 && p.nextPhysicalCheck == nil)
    }

    @Test func missedPlainUpIsDiscardedWithoutConsumingOrdinaryInput() {
        var p = KeyboardEventProcessor()
        p.configure(context: .init(processID: 1, bundleID: "test", mode: .macOS),
                    enabled: true, layoutSupported: true)
        p.reconcileNeutralHardware()
        #expect(p.process(.init(.down, keyCode: 8)) == .passThrough)
        p.invalidate()
        p.reconcileNeutralModifiers()
        #expect(p.activePressCount == 0 && p.nextPhysicalCheck == nil)
        #expect(p.process(.init(.down, keyCode: 8, isRepeat: true)) == .passThrough)
        #expect(p.process(.init(.up, keyCode: 8)) == .passThrough)
    }

    @Test func repeatOrFreshDownCancelsAnOlderReleaseCandidate() {
        var p = localProcessor()
        var down = KeyboardEvent(.down, keyCode: 8, modifiers: .control)
        down.timestamp = 1
        let expected = p.process(down)
        p.trackPhysicalShortcut(key: 8, now: 0)
        var releases = 0
        func sample(_ now: Double) {
            p.checkPhysicalShortcuts(at: now, isDown: { _ in false }) { _, _, _ in releases += 1 }
        }
        sample(3)
        #expect(p.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: true)) == expected)
        p.trackPhysicalShortcut(key: 8, now: 3.05)
        sample(3.2)
        #expect(releases == 0 && p.activePressCount == 1)
        sample(6.1)
        down.timestamp = 3
        let next = p.process(down) { _, _, _ in releases += 1 }
        p.trackPhysicalShortcut(key: 8, now: 6.15)
        sample(6.3)
        #expect(releases == 1 && next == expected && p.activePressCount == 1)
        down.phase = .up; down.timestamp = 4
        #expect(p.process(down) == expected)
        sample(100)
        #expect(releases == 1 && p.activePressCount == 0 && p.nextPhysicalCheck == nil)
    }

    @Test func unownedKeysAreNeverProbedAndAnActionNeverGetsASyntheticUp() {
        var p = KeyboardEventProcessor()
        p.configure(context: .init(processID: 10, bundleID: "com.apple.finder", mode: .macOS),
                    enabled: true, layoutSupported: true, finderEnabled: true)
        p.reconcileNeutralHardware()
        #expect(p.process(.init(.down, keyCode: 13)) == .passThrough)
        p.trackPhysicalShortcut(key: 13, now: 0)
        #expect(p.nextPhysicalCheck == nil)
        _ = p.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                            modifierSide: .leftControl, modifierDown: true))
        let cut = p.process(.init(.down, keyCode: 7, modifiers: .control))
        guard case .action(.finder(.cut), _) = cut else { Issue.record("Expected Finder cut"); return }
        p.trackPhysicalShortcut(key: 7, now: 1)
        var checked = [UInt16](), released = [UInt16]()
        for now in [4.0, 4.2] {
            p.checkPhysicalShortcuts(at: now, isDown: { checked.append($0); return false }) {
                key, _, _ in released.append(key)
            }
        }
        #expect(checked == [7, 7] && released.isEmpty)
        #expect(p.process(.init(.up, keyCode: 7)) == .suppress)
        #expect(p.process(.init(.up, keyCode: 13)) == .passThrough)
        #expect(p.activePressCount == 0 && p.nextPhysicalCheck == nil)
    }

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
