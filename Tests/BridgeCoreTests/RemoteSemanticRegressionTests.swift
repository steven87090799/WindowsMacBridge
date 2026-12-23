import Testing
@testable import BridgeCore

struct RemoteSemanticRegressionTests {
    @Test func knownAutomaticHostsUseOptionWinWithoutReinterpretingMacCommandOrOptionNavigation() {
        for transport: RemoteTransport in [.vnc, .googleRemoteDesktop] {
            for confidence: InputConfidence in [.known, .unknown] {
                var config = SourceTranslationConfiguration()
                config.context = .init(processID: 1, bundleID: "com.apple.TextEdit", mode: .macOS)
                config.enabled = true; config.layoutSupported = true; config.screenshotEnabled = true
                config.winRunEnabled = true; config.winSettingsEnabled = true; config.winTaskViewEnabled = true
                let source = RemoteProducer(processID: 42, identity: "incoming", session: 1, revision: 1,
                    transport: transport, confidence: confidence, semantics: .automatic, independentFlags: true)
                var r = RemoteSourceRouter(); r.update(.init(producers: [source]), configuration: config)
                let evidence = InputOriginEvidence(processID: 42, stateID: 123)
                for (key, flags, expected): (UInt16, Modifiers, EventDecision) in [
                    (1, [.option, .shift], .action(.screenshot(.region), ruleID: "windows.screenshot")),
                    (14, .option, .action(.system(.openFinder), ruleID: "karabiner.12")),
                    (15, .option, .rewrite(keyCode: 49, modifiers: .command, ruleID: "windows.winR")),
                    (34, .option, .action(.system(.openSettings), ruleID: "windows.winI")),
                    (48, .option, .rewrite(keyCode: 126, modifiers: .control, ruleID: "windows.winTab")),
                    (1, [.command, .shift], .passThrough), (14, .command, .passThrough),
                    (123, .option, .passThrough), (48, .command, .passThrough)
                ] {
                    var held: Modifiers = []
                    let edges: [(Modifiers, ModifierSide, UInt16)] = [(.option, .leftOption, 58),
                        (.command, .leftCommand, 55), (.shift, .leftShift, 56)]
                    for (group, side, modifierKey) in edges where flags.contains(group) {
                        held.insert(group)
                        _ = r.process(.init(.flagsChanged, keyCode: modifierKey, modifiers: held,
                            modifierSide: side, modifierDown: true), evidence: evidence)
                    }
                    let result = r.process(.init(.down, keyCode: key, modifiers: flags), evidence: evidence).decision
                    #expect(result == (confidence == .known ? expected : .passThrough))
                    _ = r.process(.init(.up, keyCode: key, modifiers: flags), evidence: evidence)
                    for (group, side, modifierKey) in edges.reversed() where flags.contains(group) {
                        held.remove(group)
                        _ = r.process(.init(.flagsChanged, keyCode: modifierKey, modifiers: held,
                            modifierSide: side, modifierDown: false), evidence: evidence)
                    }
                }
            }
        }
    }
    @Test func signedVNCInAutomaticModeTranslatesRawControlButKeepsMacCommand() {
        var r = RemoteSourceRouter()
        var config = SourceTranslationConfiguration()
        config.context = .init(processID: 1, bundleID: "com.apple.TextEdit", mode: .macOS)
        config.enabled = true; config.layoutSupported = true
        let source = RemoteProducer(processID: 42, identity: "apple-vnc", session: 1, revision: 1,
                                    transport: .vnc, confidence: .known, semantics: .automatic)
        r.update(.init(producers: [source]), configuration: config)
        let evidence = InputOriginEvidence(processID: 42, stateID: 123)
        _ = r.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                            modifierSide: .leftControl, modifierDown: true), evidence: evidence)
        let keys: [UInt16] = [8, 9, 6]
        for key in keys {
            let rule = key == 8 ? "windows.copy" : key == 9 ? "windows.paste" : "windows.undo"
            #expect(r.process(.init(.down, keyCode: key, modifiers: .control), evidence: evidence).decision ==
                    .rewrite(keyCode: key, modifiers: .command, ruleID: rule))
            _ = r.process(.init(.up, keyCode: key, modifiers: .control), evidence: evidence)
        }
        _ = r.process(.init(.flagsChanged, keyCode: 59, modifiers: [],
                            modifierSide: .leftControl, modifierDown: false), evidence: evidence)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .command), evidence: evidence).decision == .passThrough)
    }
    @Test func vncWindowsPreferenceTranslatesClipboardAndUndoAfterRouteUpdate() {
        var r = RemoteSourceRouter()
        var config = SourceTranslationConfiguration()
        config.context = .init(processID: 1, bundleID: "com.apple.TextEdit", mode: .macOS)
        config.enabled = true; config.layoutSupported = true
        let automatic = RemoteProducer(processID: 42, identity: "apple-vnc", session: 1, revision: 1,
                                       transport: .vnc, confidence: .likely, semantics: .automatic)
        r.update(.init(producers: [automatic]), configuration: config)
        let windows = RemoteProducer(processID: 42, identity: "apple-vnc", session: 1, revision: 2,
                                     transport: .vnc, confidence: .likely, semantics: .windows)
        r.update(.init(producers: [windows]), configuration: config)
        let source = InputOriginEvidence(processID: 42, stateID: 123)
        _ = r.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                            modifierSide: .leftControl, modifierDown: true), evidence: source)
        let keys: [UInt16] = [8, 9, 6]
        for key in keys {
            #expect(r.process(.init(.down, keyCode: key, modifiers: .control), evidence: source).decision ==
                    .rewrite(keyCode: key, modifiers: .command,
                             ruleID: key == 8 ? "windows.copy" : key == 9 ? "windows.paste" : "windows.undo"))
            _ = r.process(.init(.up, keyCode: key, modifiers: .control), evidence: source)
        }
    }
    @Test func vncKeepsReportedCommandWhenItsRecordedModifierEdgesDisagree() {
        var config = SourceTranslationConfiguration()
        config.context = .init(processID: 9, bundleID: "com.apple.finder", mode: .macOS)
        config.enabled = true
        config.layoutSupported = true
        config.finderEnabled = true
        let source = RemoteProducer(processID: 42, identity: "apple-vnc", session: 1, revision: 1,
                                    transport: .vnc, confidence: .known)
        var router = RemoteSourceRouter()
        router.update(.init(producers: [source]), configuration: config)
        edge(&router, side: .leftControl, key: 59, flags: .control, down: true)
        // A Command+D posted without a preceding Command edge must not become Finder Ctrl+D.
        for phase: KeyPhase in [.down, .up] {
            #expect(router.process(.init(phase, keyCode: 2, modifiers: .command), evidence: evidence).decision == .passThrough)
        }
        edge(&router, side: .leftControl, key: 59, flags: [], down: false)
        edge(&router, side: .leftControl, key: 59, flags: .control, down: true)
        #expect(router.process(.init(.down, keyCode: 2, modifiers: .control), evidence: evidence).decision ==
                .action(.finder(.trash), ruleID: "finder.deleteCtrlD"))
    }
    @Test func duplicateIndependentRightAltEdgesPreserveTheAppSwitchReleaseSide() {
        var r = router(semantics: .windows)
        for _ in 0..<2 {
            _ = r.process(.init(.flagsChanged, keyCode: 54, modifiers: .command,
                modifierSide: .rightCommand), evidence: evidence)
        }
        let result = r.process(.init(.down, keyCode: 48, modifiers: .command), evidence: evidence)
        #expect(result.decision == .rewrite(keyCode: 48, modifiers: .command, ruleID: "windows.nativeAppSwitch"))
        _ = r.process(.init(.up, keyCode: 48, modifiers: .command), evidence: evidence)
        var released = [UInt16]()
        r.invalidate { key, _, _ in released.append(key) }
        #expect(released == [54])
    }

    private func router(semantics: RemoteSemantics = .automatic, independent: Bool = true) -> RemoteSourceRouter {
        var r = RemoteSourceRouter(); var c = SourceTranslationConfiguration()
        c.context = .init(processID: 1, bundleID: "browser", mode: .macOS, isBrowser: true)
        c.enabled = true; c.layoutSupported = true; c.altF4Enabled = true; c.screenshotEnabled = true
        r.update(.init(producers: [.init(processID: 42, identity: "google", session: 1, revision: 1,
                                       transport: .googleRemoteDesktop, confidence: .known, semantics: semantics, independentFlags: independent)]), configuration: c)
        return r
    }
    private let evidence = InputOriginEvidence(processID: 42, stateID: 0)
    private func edge(_ r: inout RemoteSourceRouter, side: ModifierSide, key: UInt16, flags: Modifiers, down: Bool) {
        _ = r.process(.init(.flagsChanged, keyCode: key, modifiers: flags, modifierSide: side, modifierDown: down), evidence: evidence)
    }
    @Test func verifiedGoogleCanStartWithItsOwnControlFlagsWithoutAnEarlierEdge() {
        for key: UInt16 in [8, 7, 9, 0, 6, 115, 123, 124] {
            var aggregate = router(), explicit = router()
            edge(&explicit, side: .leftControl, key: 59, flags: .control, down: true)
            for phase: KeyPhase in [.down, .up] {
                let event = KeyboardEvent(phase, keyCode: key, modifiers: .control)
                let expected = explicit.process(event, evidence: evidence).decision
                let observed = aggregate.process(event, evidence: evidence).decision
                #expect(observed == expected)
                if phase == .down { #expect(observed != .passThrough) }
            }
        }
        for flags: Modifiers in [.command, [.command, .control]] {
            var r = router()
            for phase: KeyPhase in [.down, .up] {
                #expect(r.process(.init(phase, keyCode: 8, modifiers: flags), evidence: evidence).decision == .passThrough)
            }
        }
        var mixed = router(independent: false)
        #expect(mixed.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence).decision == .passThrough)
    }

    @Test(arguments: [59.999, 60.0, 61.0])
    func idleFinderStreamDoesNotCarryAnOldMoveIntoTheNextSession(gap: Double) throws {
        var config = SourceTranslationConfiguration()
        config.context = .init(processID: 1, bundleID: "com.apple.finder", mode: .macOS)
        config.enabled = true; config.layoutSupported = true; config.finderEnabled = true
        let host = RemoteProducer(processID: 42, identity: "google", session: 1, revision: 1,
            transport: .googleRemoteDesktop, confidence: .known, independentFlags: true)
        var r = RemoteSourceRouter()
        r.update(.init(producers: [host]), configuration: config)
        let x = r.process(.init(.down, keyCode: 7, modifiers: .control), evidence: evidence, now: 1)
        guard case .action(.finder(.cut), _) = x.decision else { Issue.record("Expected cut"); return }
        let original = try #require(x.validity)
        _ = r.process(.init(.up, keyCode: 7), evidence: evidence, now: 2)
        #expect(r.nextExpiry == nil)
        let other = InputOriginEvidence(processID: 42, stateID: 77)
        let peer = r.process(.init(.down, keyCode: 123, modifiers: .control), evidence: other, now: 2)
        _ = r.process(.init(.up, keyCode: 123), evidence: other, now: 2)
        // A global clipboard ticket does not belong to this other stream.
        _ = r.process(.init(.down, keyCode: 123, modifiers: .control), evidence: other, now: 2 + gap)
        _ = r.process(.init(.up, keyCode: 123), evidence: other, now: 2 + gap)
        // Even a modifier event arriving before V must break continuity.
        _ = r.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
            modifierSide: .leftControl, modifierDown: true), evidence: evidence, now: 2 + gap)
        let v = r.process(.init(.down, keyCode: 9, modifiers: .control), evidence: evidence, now: 2.1 + gap)
        guard case .action(.finder(.paste), _) = v.decision else { Issue.record("Expected paste validation"); return }
        #expect(original.isCurrent == (gap < 60))
        #expect((original == v.validity) == (gap < 60))
        #expect(host.work.isCurrent && v.validity?.isCurrent == true && peer.validity?.isCurrent == true)
    }

    @Test func staleGoogleEdgesCannotChangeANewerChordsFlagsOrExpiry() {
        var r = router()
        var event = KeyboardEvent(.down, keyCode: 9, modifiers: .control)
        event.timestamp = 100
        let down = r.process(event, evidence: evidence, now: 1)
        #expect(down.decision == .rewrite(keyCode: 9, modifiers: .command, ruleID: "windows.paste"))
        event.isRepeat = true
        event.timestamp = 120
        #expect(r.process(event, evidence: evidence, now: 2).decision == down.decision)
        event.modifiers = [.control, .option]
        #expect(r.process(event, evidence: evidence, now: 40).decision == .suppress)
        event.phase = .up; event.isRepeat = false; event.modifiers = []; event.timestamp = 90
        #expect(r.process(event, evidence: evidence, now: 41).decision == .suppress)
        #expect(r.nextExpiry == 62)
        #expect(r.pointerModifiers(for: evidence, now: 42) == .control)
        event.phase = .down; event.isRepeat = true; event.modifiers = .control; event.timestamp = 130
        #expect(r.process(event, evidence: evidence, now: 43).decision == down.decision)
        event.modifiers = [.control, .option]; event.timestamp = 140
        #expect(r.process(event, evidence: evidence, now: 44).decision == .suppress)
        event.phase = .up; event.isRepeat = false; event.modifiers = []; event.timestamp = 150
        #expect(r.process(event, evidence: evidence, now: 45).decision ==
                .rewrite(keyCode: 9, modifiers: [], ruleID: "windows.paste"))
        #expect(r.nextExpiry == nil)
    }

    @Test func lateRemoteRepeatCannotRenewAnExpiredHeldPressBeforeTimerRuns() {
        var r = router()
        let down = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 10)
        var released = [UInt16]()
        let late = r.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: true),
                             evidence: evidence, now: 70) { key, _, _ in released.append(key) }
        #expect(late.decision == .suppress)
        #expect(down.validity?.isCurrent == false && late.validity?.isCurrent == true)
        #expect(r.process(.init(.up, keyCode: 8), evidence: evidence, now: 71).decision == .suppress)
        r.expire(at: 72) { key, _, _ in released.append(key) }
        #expect(released == [8])
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 73).decision == down.decision)
    }

    @Test func delayedExpiryReleasesOnlyTheOwnedSwitcherSideAndIgnoresPower() {
        var r = router(semantics: .windows)
        _ = r.process(.init(.flagsChanged, keyCode: 54, modifiers: .command,
            modifierSide: .rightCommand, modifierDown: true), evidence: evidence, now: 1)
        _ = r.process(.init(.down, keyCode: 48, modifiers: .command), evidence: evidence, now: 2)
        _ = r.process(.init(.up, keyCode: 48, modifiers: .command), evidence: evidence, now: 3)
        #expect(r.hasNativeAppSwitchSession(evidence, now: 3))
        #expect(r.hasNativeAppSwitchSession(evidence, now: 62.999))
        #expect(!r.hasNativeAppSwitchSession(evidence, now: 63))
        #expect(r.process(.init(.down, keyCode: 127), evidence: evidence, now: 62).decision == .passThrough)
        #expect(r.nextExpiry == 63)
        var released = [UInt16]()
        let next = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 63) {
            key, flags, _ in
            released.append(key)
            #expect(flags.isEmpty)
        }
        #expect(released == [54] && !r.hasNativeAppSwitchSession(evidence, now: 63))
        #expect(next.decision == .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
    }

    @Test func googleRawWindowsSemanticMatrixPairsEveryDownAndUp() {
        let cases: [(UInt16, Modifiers, UInt16, Modifiers)] = [
            (8,.control,8,.command), (9,.control,9,.command), (7,.control,7,.command), (0,.control,0,.command),
            (6,.control,6,.command), (16,.control,6,[.command,.shift]), (3,.control,3,.command), (1,.control,1,.command),
            (35,.control,35,.command), (13,.control,13,.command), (17,.control,17,.command),
            (17,[.control,.shift],17,[.command,.shift]), (45,.control,45,.command),
            (123,.control,123,.option), (124,.control,124,.option), (123,[.control,.shift],123,[.option,.shift]),
            (124,[.control,.shift],124,[.option,.shift]), (51,.control,51,.option),
            (115,[],123,.command), (119,[],124,.command), (115,.shift,123,[.command,.shift]), (119,.shift,124,[.command,.shift])]
        for (key, input, outputKey, flags) in cases {
            var r = router()
            if input.contains(.control) { edge(&r, side: .leftControl, key: 59, flags: .control, down: true) }
            if input.contains(.shift) { edge(&r, side: .leftShift, key: 56, flags: input, down: true) }
            for phase: KeyPhase in [.down,.up] {
                let decision = r.process(.init(phase, keyCode: key, modifiers: input), evidence: evidence).decision
                if key == 115 || key == 119 {
                    let action: TextNavigationAction = key == 115 ?
                        (input.contains(.shift) ? .selectHome : .home) : (input.contains(.shift) ? .selectEnd : .end)
                    #expect(decision == (phase == .down ? .action(.textNavigation(action), ruleID: "text.contextual." + action.rawValue) : .suppress))
                    continue
                }
                guard case .rewrite(let actualKey, let actualFlags, _) = decision else { Issue.record("Missing translation \(key)/\(input) in \(phase)"); continue }
                #expect(actualKey == outputKey && actualFlags == flags)
            }
        }
    }
    @Test func controlAfterCopyOverlappingNavigationAndReleaseOrdersNeverInheritCommand() {
        for releaseControlFirst in [false,true] {
            var r = router(); edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
            _ = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence)
            let arrow = r.process(.init(.down, keyCode: 124, modifiers: .control), evidence: evidence)
            #expect(arrow.decision == .rewrite(keyCode: 124, modifiers: .option, ruleID: "karabiner.33"))
            if releaseControlFirst { edge(&r, side: .leftControl, key: 59, flags: [], down: false) }
            _ = r.process(.init(.up, keyCode: 8, modifiers: releaseControlFirst ? [] : .control), evidence: evidence)
            _ = r.process(.init(.up, keyCode: 124, modifiers: releaseControlFirst ? [] : .control), evidence: evidence)
            if !releaseControlFirst {
                #expect(r.process(.init(.down, keyCode: 48, modifiers: .control), evidence: evidence).decision == .passThrough)
                _ = r.process(.init(.up, keyCode: 48, modifiers: .control), evidence: evidence)
                edge(&r, side: .leftControl, key: 59, flags: [], down: false)
            }
            #expect(r.process(.init(.down, keyCode: 0), evidence: evidence).decision == .passThrough)
        }
    }
    @Test func independentFlagsPreserveBothModifierSidesAndReleaseOrder() {
        for leftFirst in [false,true] {
            var r = router()
            edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
            edge(&r, side: .rightControl, key: 62, flags: .control, down: true)
            _ = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence)
            edge(&r, side: leftFirst ? .leftControl : .rightControl, key: leftFirst ? 59 : 62, flags: .control, down: false)
            #expect(r.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: true), evidence: evidence).decision ==
                    .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
            edge(&r, side: leftFirst ? .rightControl : .leftControl, key: leftFirst ? 62 : 59, flags: [], down: false)
            #expect(r.process(.init(.down, keyCode: 8, isRepeat: true), evidence: evidence).decision == .suppress)
            _ = r.process(.init(.up, keyCode: 8), evidence: evidence)
        }
    }
    @Test func genericOverrideUsesOnlyOwnModifierEdgesEvenWithOtherSourcesFlags() {
        var r = router(semantics: .windows, independent: false)
        edge(&r, side: .leftControl, key: 59, flags: [.control,.shift,.command], down: true)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: [.control,.shift,.command]), evidence: evidence).decision ==
                .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
        _ = r.process(.init(.up, keyCode: 8, modifiers: [.control,.shift,.command]), evidence: evidence)
        edge(&r, side: .leftControl, key: 59, flags: [.control,.shift], down: false)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: [.control,.shift]), evidence: evidence).decision == .passThrough)
    }
    @Test func screenshotsAndAXCloseAreActionsAndAlreadyMacChordsPassThrough() {
        var r = router(semantics: .windows)
        edge(&r, side: .leftCommand, key: 55, flags: .command, down: true)
        #expect(r.process(.init(.down, keyCode: 118, modifiers: .command), evidence: evidence).decision == .action(.window(.close), ruleID: "windows.altF4"))
        _ = r.process(.init(.up, keyCode: 118, modifiers: .command), evidence: evidence)
        #expect(r.process(.init(.down, keyCode: 105, modifiers: .command), evidence: evidence).decision == .action(.screenshot(.activeWindow), ruleID: "windows.screenshot"))
        _ = r.process(.init(.up, keyCode: 105, modifiers: .command), evidence: evidence)
        edge(&r, side: .leftCommand, key: 55, flags: [], down: false)
        for key: UInt16 in [8,9,7,0,6,1,3,13,17,45] {
            #expect(r.process(.init(.down, keyCode: key, modifiers: .command), evidence: evidence).decision == .passThrough)
            _ = r.process(.init(.up, keyCode: key, modifiers: .command), evidence: evidence)
        }
    }
    @Test func lostTransportLeaseReleasesOnlyThatSourceAndCancelsItsWork() {
        var r = router(); edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
        let work = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 10)
        var releases = [(UInt16, Modifiers, Int32)]()
        r.expire(at: 71) { releases.append(($0,$1,$2)) }
        #expect(releases.count == 1 && releases[0].0 == 8 && work.validity?.isCurrent == false)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: true), evidence: evidence, now: 72).decision == .suppress)
        _ = r.process(.init(.up, keyCode: 8), evidence: evidence, now: 73)
        edge(&r, side: .leftControl, key: 59, flags: [], down: false)
        edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 74).decision != .passThrough)
    }
    @Test func verifiedGoogleRecoversAfterExpiryWithoutLosingProtectionAgainstLateRepeats() {
        var r = router()
        let copy = EventDecision.rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy")
        let earlier = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 1)
        #expect(earlier.decision == copy)
        var released = [UInt16]()
        r.expire(at: 61) { key, _, _ in released.append(key) }
        #expect(released == [8] && earlier.validity?.isCurrent == false)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: true),
                          evidence: evidence, now: 62).decision == .suppress)
        #expect(r.nextExpiry == nil)
        let paste = r.process(.init(.down, keyCode: 9, modifiers: .control), evidence: evidence, now: 62.5)
        #expect(paste.decision == .rewrite(keyCode: 9, modifiers: .command, ruleID: "windows.paste"))
        #expect(r.process(.init(.up, keyCode: 8), evidence: evidence, now: 63).decision == .suppress)
        #expect(r.process(.init(.down, keyCode: 8, isRepeat: true),
                          evidence: evidence, now: 63.1).decision == .suppress)
        #expect(r.nextExpiry == 122.5)
        #expect(r.pointerModifiers(for: evidence, now: 63.2) == .control)
        #expect(r.process(.init(.down, keyCode: 9, modifiers: .control, isRepeat: true),
                          evidence: evidence, now: 63.3).decision == paste.decision)
        #expect(r.process(.init(.up, keyCode: 9, modifiers: .control),
                          evidence: evidence, now: 63.4).decision == paste.decision)
        for phase: KeyPhase in [.down, .up] {
            #expect(r.process(.init(phase, keyCode: 8, modifiers: .control), evidence: evidence, now: 64).decision == copy)
        }
    }
    @Test func freshRemoteDownAfterLeaseExpiryDoesNotRequireTheMissingKeyUp() {
        var r = router()
        edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
        let copy = EventDecision.rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy")
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 10).decision == copy)
        var releases = [UInt16]()
        r.expire(at: 71) { key, _, _ in releases.append(key) }
        #expect(releases == [8] && r.nextExpiry == nil)
        edge(&r, side: .leftControl, key: 59, flags: [], down: false)
        edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
        #expect(r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence, now: 72).decision == copy)
        #expect(r.process(.init(.up, keyCode: 8, modifiers: .control), evidence: evidence, now: 73).decision == copy)
    }
    @Test func boundedSourceStormCannotCreateUnboundedLedgersOrInbox() {
        let inbox = InputProducerInbox()
        for pid: Int32 in 1...10_000 { inbox.observe(pid) }
        #expect(inbox.take().count == 16 && inbox.take().isEmpty)
        var r = router(); edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
        for _ in 0..<20_000 {
            _ = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence)
            _ = r.process(.init(.up, keyCode: 8, modifiers: .control), evidence: evidence)
        }
        var releases = 0; r.invalidate { _,_,_ in releases += 1 }
        #expect(releases == 0 && r.translatedCount == 20_000)
    }
    @Test func rightAltAppSwitchLossReleasesItsCommandSideAndRevokesWork() {
        var r = router(semantics: .windows)
        #expect(!r.hasNativeAppSwitchSession(evidence, now: 0))
        edge(&r, side: .rightCommand, key: 54, flags: .command, down: true)
        let work = r.process(.init(.down, keyCode: 48, modifiers: .command), evidence: evidence)
        #expect(r.hasNativeAppSwitchSession(evidence, now: 0))
        #expect(!r.hasNativeAppSwitchSession(.init(processID: 43, stateID: 0), now: 0))
        _ = r.process(.init(.up, keyCode: 48, modifiers: .command), evidence: evidence)
        var releases = [UInt16]()
        r.invalidate { key, _, _ in releases.append(key) }
        #expect(!r.hasNativeAppSwitchSession(evidence, now: 0))
        #expect(releases == [54] && work.validity?.isCurrent == false)
    }
    @Test func hostTransitionsRevokeRemoteJobsAndNeverReviveHeldShortcut() {
        let p = RemoteProducer(processID: 42, identity: "google", session: 1, revision: 1,
                               transport: .googleRemoteDesktop, confidence: .known, independentFlags: true)
        var baseline = SourceTranslationConfiguration(); baseline.enabled = true; baseline.layoutSupported = true
        baseline.context = .init(processID: 1, bundleID: "editor", mode: .macOS)
        var transitions = [SourceTranslationConfiguration]()
        var paused = baseline; paused.enabled = false; transitions.append(paused)
        var secureOrSession = baseline; secureOrSession.enabled = false; secureOrSession.generation = 2; transitions.append(secureOrSession)
        var backendOrGeneration = baseline; backendOrGeneration.generation = 3; transitions.append(backendOrGeneration)
        var appSwitch = baseline; appSwitch.context = .init(processID: 2, bundleID: "other", mode: .macOS); transitions.append(appSwitch)
        for changed in transitions {
            var r = RemoteSourceRouter(); let routing = InputRoutingSnapshot(producers: [p])
            r.update(routing, configuration: baseline)
            edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
            let work = r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence)
            var released = 0; r.update(routing, configuration: changed) { _,_,_ in released += 1 }
            #expect(released == 1 && work.validity?.isCurrent == false && p.work.isCurrent)
            r.update(routing, configuration: baseline)
            #expect(r.process(.init(.down, keyCode: 8, modifiers: .control, isRepeat: true), evidence: evidence).decision == .suppress)
            _ = r.process(.init(.up, keyCode: 8, modifiers: .control), evidence: evidence)
            edge(&r, side: .leftControl, key: 59, flags: [], down: false)
            edge(&r, side: .leftControl, key: 59, flags: .control, down: true)
            #expect(r.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence).decision ==
                    .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
        }
    }
}
