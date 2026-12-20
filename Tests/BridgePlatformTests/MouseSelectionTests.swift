import CoreGraphics
import Testing
import BridgeCore
@testable import BridgePlatform

struct MouseSelectionTests {
    @Test func onlyLeftGesturesRunBeforeWindowServerResolvesControlClick() {
        let pointer = InputEngine.TapKind.pointer
        let keyboard = InputEngine.TapKind.keyboard
        #expect(pointer.location == .cgSessionEventTap)
        #expect(pointer.placement == .headInsertEventTap)
        #expect(keyboard.location == .cgAnnotatedSessionEventTap)
        #expect(keyboard.mask == KeyboardEventTapCoverage.requiredEvents)
        let events: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        #expect(pointer.mask == events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) })
        #expect(pointer.mask & keyboard.mask == 0)
    }

    @Test func pointerReadinessRequiresAllThreeEventsAtSessionEntry() {
        let pointer = InputEngine.TapKind.pointer
        var entry = CGEventTapInformation()
        entry.tappingProcess = 123
        entry.options = .defaultTap
        entry.enabled = true
        entry.eventsOfInterest = pointer.mask
        func verified(_ info: CGEventTapInformation) -> Bool {
            KeyboardEventTapCoverage.isVerified([info], processID: 123, tapPoint: pointer.location,
                                                 requiredMask: pointer.mask)
        }
        entry.tapPoint = .cgAnnotatedSessionEventTap
        #expect(!verified(entry))
        entry.tapPoint = .cgSessionEventTap
        #expect(verified(entry))
        entry.eventsOfInterest &= ~(1 << CGEventType.leftMouseUp.rawValue)
        #expect(!verified(entry))
    }

    @Test func photosMatchesPhysicalCommandOnBothSidesThroughEarlyRelease() throws {
        var config = configuration()
        config.context.bundleID = "com.apple.Photos"
        for (control, command): (UInt64, UInt64) in [(0x40001, 0x100008), (0x42000, 0x100010)] {
            var rewriter = MouseSelectionRewriter()
            for type in [CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let click = try event(type, flags: CGEventFlags(rawValue: type == .leftMouseDown ? control : 0))
                #expect(apply(click, to: &rewriter, config: config))
                #expect(click.flags.rawValue == command)
                #expect(EventRewriter.isGeneratedByBridge(click))
                #expect(!apply(click, to: &rewriter, config: config))
            }
            for type in [CGEventType.rightMouseDown, .rightMouseDragged, .rightMouseUp] {
                let right = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                    mouseCursorPosition: .zero, mouseButton: .right))
                right.flags = CGEventFlags(rawValue: control)
                #expect(!apply(right, to: &rewriter, config: config))
                #expect(right.flags.rawValue == control)
                #expect(right.getIntegerValueField(.mouseEventButtonNumber) == 1)
            }
        }
    }

    private func configuration() -> EngineConfiguration {
        var config = EngineConfiguration()
        config.enabled = true
        config.context = ApplicationContext(processID: 100, bundleID: "com.apple.finder", mode: .macOS)
        return config
    }
    private func event(_ type: CGEventType, flags: CGEventFlags = .maskControl,
                       pid: Int64 = 0, state: Int64 = 1, target: Int64 = 100) throws -> CGEvent {
        let event = try #require(type == .flagsChanged ?
            CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: true) :
            CGEvent(mouseEventSource: nil, mouseType: type,
                mouseCursorPosition: CGPoint(x: 42, y: 84), mouseButton: .left))
        event.flags = flags
        event.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
        event.setIntegerValueField(.eventSourceStateID, value: state)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: target)
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
    }
    private func apply(_ event: CGEvent, to rewriter: inout MouseSelectionRewriter,
                       config: EngineConfiguration, active: Bool = true) -> Bool {
        let evidence = InputOriginEvidence(processID: Int32(event.getIntegerValueField(.eventSourceUnixProcessID)),
            stateID: event.getIntegerValueField(.eventSourceStateID))
        let origin = config.inputRouting.classify(evidence, physicalBackend: config.physicalBackend)
        return rewriter.apply(to: event, origin: origin, configuration: config, active: active)
    }
    private func producer(semantics: RemoteSemantics = .automatic, confidence: InputConfidence = .known,
                          transport: RemoteTransport = .googleRemoteDesktop) -> RemoteProducer {
        RemoteProducer(processID: 42, identity: "host", session: 1, revision: 1,
            transport: transport, confidence: confidence, semantics: semantics, independentFlags: true)
    }

    @Test func localCtrlClickAndRepeatedSelectionUseCommandWithoutChangingClickMetadata() throws {
        var rewriter = MouseSelectionRewriter()
        let config = configuration()
        for _ in 0..<3 {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                // Real left/right Control include device-dependent side bits.
                let click = try event(type, flags: CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x2001))
                let timestamp = click.timestamp
                #expect(apply(click, to: &rewriter, config: config))
                #expect(click.flags.rawValue == 0x100018)
                #expect(click.type == type && click.location == CGPoint(x: 42, y: 84))
                #expect(click.timestamp == timestamp)
                #expect(click.getIntegerValueField(.mouseEventClickState) == 1)
                #expect(click.getIntegerValueField(.eventTargetUnixProcessID) == 100)
            }
        }
    }
    @Test func shiftSelectionKeepsThePhysicalShiftSideAndDoesNotChangeNativeCommand() throws {
        var config = configuration()
        config.context.bundleID = "com.apple.Photos"
        var rewriter = MouseSelectionRewriter()
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let click = try event(type, flags: CGEventFlags(rawValue: 0x60003))
            #expect(apply(click, to: &rewriter, config: config))
            #expect(click.flags.rawValue == 0x12000a)
        }
        let native = try event(.leftMouseDown, flags: CGEventFlags(rawValue: 0x100008))
        #expect(!apply(native, to: &rewriter, config: config))
        #expect(native.flags.rawValue == 0x100008)
        #expect(!EventRewriter.isGeneratedByBridge(native))
    }

    @Test func mixedRemotePointerRequiresItsOwnLiveControlEdgeButStillPairsEarlyRelease() throws {
        for transport: RemoteTransport in [.vnc, .generic] {
            var rewriter = MouseSelectionRewriter(), config = configuration()
            let host = RemoteProducer(processID: 42, identity: "host", session: 1, revision: 1,
                transport: transport, confidence: transport == .vnc ? .known : .unknown,
                semantics: transport == .vnc ? .automatic : .windows, independentFlags: false)
            config.inputRouting = .init(producers: [host])
            var router = RemoteSourceRouter(), route = SourceTranslationConfiguration()
            route.enabled = true; route.layoutSupported = true; route.context = config.context
            router.update(config.inputRouting, configuration: route)
            let origin = InputOriginEvidence(processID: 42, stateID: -1)
            let click = try event(.leftMouseDown, pid: 42, state: -1)
            #expect(!apply(click, to: &rewriter, config: config))
            _ = router.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                                     modifierSide: .leftControl, modifierDown: true), evidence: origin, now: 1)
            #expect(router.pointerModifiers(for: .init(processID: 42, stateID: 0), now: 2) == nil)
            #expect(router.pointerModifiers(for: origin, now: 61) == nil)
            let ownFlags = router.pointerModifiers(for: origin, now: 2)
            #expect(ownFlags == .control)
            let translated = rewriter.apply(to: click, origin: .remote(0), configuration: config,
                                              active: true, sourceModifiers: ownFlags)
            #expect(translated)
            #expect(click.flags == .maskCommand)
            _ = router.process(.init(.flagsChanged, keyCode: 59, modifiers: [],
                                     modifierSide: .leftControl, modifierDown: false), evidence: origin, now: 3)
            let release = try event(.leftMouseUp, flags: [], pid: 42, state: -1)
            #expect(apply(release, to: &rewriter, config: config) && release.flags == .maskCommand)
            host.work.invalidate()
            #expect(router.pointerModifiers(for: origin, now: 4) == nil)
        }
    }

    @Test func windowsGoogleRemoteCtrlClickUsesItsOwnPointerFlags() throws {
        var rewriter = MouseSelectionRewriter(), config = configuration()
        config.inputRouting = InputRoutingSnapshot(producers: [producer()])
        // No keyboard modifier edges are required from another source/stream.
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let click = try event(type, flags: [.maskControl, .maskShift], pid: 42, state: -1)
            #expect(apply(click, to: &rewriter, config: config))
            #expect(click.flags == [.maskCommand, .maskShift])
            #expect(click.getIntegerValueField(.eventSourceUnixProcessID) == 42)
        }
    }
    @Test func releaseCtrlBeforeMouseUpStillPairsTheSelectionAndLeavesNextClickPlain() throws {
        var rewriter = MouseSelectionRewriter()
        let config = configuration()
        #expect(apply(try event(.leftMouseDown), to: &rewriter, config: config))
        for type in [CGEventType.leftMouseDragged, .leftMouseUp] {
            let click = try event(type, flags: [])
            #expect(apply(click, to: &rewriter, config: config))
            #expect(click.flags == .maskAlternate)
        }
        let next = try event(.leftMouseDown, flags: [])
        #expect(!apply(next, to: &rewriter, config: config) && next.flags.isEmpty)
        #expect(!apply(try event(.leftMouseUp), to: &rewriter, config: config))
    }
    @Test func missingIntermediateDragRecipientNeverTransfersOrRewritesAnUnverifiedDrop() throws {
        for shift in [false, true] {
            let flags: CGEventFlags = shift ? [.maskControl, .maskShift] : .maskControl
            let expected: CGEventFlags = shift ? [.maskCommand, .maskAlternate] : .maskAlternate
            for target: Int64 in [0, 100, 200] {
                var rewriter = MouseSelectionRewriter(), config = configuration()
                config.recipients[200] = .init(processID: 200, bundleID: "other", mode: .macOS)
                #expect(apply(try event(.leftMouseDown, flags: flags), to: &rewriter, config: config))
                let missing = try event(.leftMouseDragged, flags: flags, target: 0)
                #expect(!apply(missing, to: &rewriter, config: config) && missing.flags == flags)
                let up = try event(.leftMouseUp, flags: [], target: target)
                let handled = apply(up, to: &rewriter, config: config)
                #expect(handled == (target == 100))
                #expect(up.flags == (target == 100 ? expected : []))
                #expect(!apply(try event(.leftMouseUp, flags: []), to: &rewriter, config: config))
            }
        }
    }

    @Test func finderCtrlDragCopiesAndCtrlShiftDragMakesAliasInsteadOfMoving() throws {
        for shift in [false, true] {
            var rewriter = MouseSelectionRewriter()
            let config = configuration()
            let input: CGEventFlags = shift ? [.maskControl, .maskShift] : .maskControl
            #expect(apply(try event(.leftMouseDown, flags: input), to: &rewriter, config: config))
            let drag = try event(.leftMouseDragged, flags: input)
            #expect(apply(drag, to: &rewriter, config: config))
            let expected: CGEventFlags = shift ? [.maskCommand, .maskAlternate] : .maskAlternate
            #expect(drag.flags == expected)
            let drop = try event(.leftMouseUp, flags: [])
            #expect(apply(drop, to: &rewriter, config: config) && drop.flags == expected)
        }
    }
    @Test func nativeModifiersRightClickAndUnpairedEventsAreUntouched() throws {
        let config = configuration()
        for flags: CGEventFlags in [[], .maskCommand, .maskAlternate,
                                    [.maskControl, .maskAlternate], [.maskControl, .maskCommand],
                                    [.maskControl, .maskSecondaryFn]] {
            var rewriter = MouseSelectionRewriter()
            let click = try event(.leftMouseDown, flags: flags)
            #expect(!apply(click, to: &rewriter, config: config) && click.flags == flags)
        }
        for type in [CGEventType.rightMouseDown, .rightMouseUp, .otherMouseDown, .mouseMoved,
                     .flagsChanged, .leftMouseUp, .leftMouseDragged] {
            var rewriter = MouseSelectionRewriter()
            let click = try event(type)
            #expect(!apply(click, to: &rewriter, config: config) && click.flags == .maskControl)
        }
    }
    @Test func unknownAndNativeRemoteSourcesAreNotGuessedFromAPIDOrVNCName() throws {
        for remote in [producer(confidence: .unknown), producer(confidence: .likely, transport: .vnc),
                       producer(semantics: .macOS), producer(semantics: .alreadyTranslated)] {
            var rewriter = MouseSelectionRewriter(), config = configuration()
            config.inputRouting = InputRoutingSnapshot(producers: [remote])
            #expect(!apply(try event(.leftMouseDown, pid: 42), to: &rewriter, config: config))
        }
        var rewriter = MouseSelectionRewriter(), config = configuration()
        #expect(!apply(try event(.leftMouseDown, pid: 999), to: &rewriter, config: config))
        config.inputRouting = InputRoutingSnapshot(producers: [producer(semantics: .windows, confidence: .unknown, transport: .generic)])
        #expect(apply(try event(.leftMouseDown, pid: 42), to: &rewriter, config: config))
    }
    @Test func discoveryDoesNotCancelOtherGesturesOrTransferThemToAReplacementPID() throws {
        var rewriter = MouseSelectionRewriter(), config = configuration()
        let initial = producer(transport: .vnc)
        config.inputRouting = InputRoutingSnapshot(producers: [initial])
        let unrelated = RemoteProducer(processID: 84, identity: "other", session: 1, revision: 1,
            transport: .generic, confidence: .unknown)
        for pid: Int64 in [0, 42] {
            #expect(apply(try event(.leftMouseDown, pid: pid), to: &rewriter, config: config))
        }
        let expanded = InputRoutingSnapshot(producers: [unrelated, initial])
        rewriter.reconcileSources(from: config.inputRouting, to: expanded)
        config.inputRouting = expanded
        for pid: Int64 in [0, 42] {
            #expect(apply(try event(.leftMouseDragged, pid: pid), to: &rewriter, config: config))
        }
        let replaced = InputRoutingSnapshot(producers: [producer(transport: .vnc)])
        rewriter.reconcileSources(from: expanded, to: replaced)
        config.inputRouting = replaced
        #expect(!apply(try event(.leftMouseUp, pid: 42), to: &rewriter, config: config))
        #expect(apply(try event(.leftMouseUp), to: &rewriter, config: config))
    }

    @Test func revokedSourceAndAnotherSourceCannotReuseHeldClick() throws {
        var rewriter = MouseSelectionRewriter(), config = configuration()
        let remote = producer()
        config.inputRouting = InputRoutingSnapshot(producers: [remote])
        #expect(apply(try event(.leftMouseDown, pid: 42), to: &rewriter, config: config))
        #expect(!apply(try event(.leftMouseUp), to: &rewriter, config: config))
        #expect(!apply(try event(.leftMouseUp, pid: 42, state: -1), to: &rewriter, config: config))
        remote.work.invalidate()
        #expect(!apply(try event(.leftMouseUp, pid: 42), to: &rewriter, config: config))
    }
    @Test func pauseSessionGapAndChangedRecipientCannotCarryCommandIntoNewClick() throws {
        for change in 0..<5 {
            var rewriter = MouseSelectionRewriter(), config = configuration()
            #expect(apply(try event(.leftMouseDown), to: &rewriter, config: config))
            switch change {
            case 0: config.enabled = false
            case 1: config.sessionActive = false
            case 2: rewriter.invalidate()
            case 3: config.context.mode = .remoteWindows
            default: config.context = ApplicationContext(processID: 101, bundleID: "other", mode: .macOS)
            }
            let up = try event(.leftMouseUp, target: change == 4 ? 101 : 100)
            #expect(!apply(up, to: &rewriter, config: config) && up.flags == .maskControl)
        }
        var rewriter = MouseSelectionRewriter()
        #expect(!apply(try event(.leftMouseDown), to: &rewriter, config: configuration(), active: false))
    }
    @Test func actualRecipientProtectionAndKeyboardScopeApplyToMouseToo() throws {
        for mode in [ApplicationMode.remoteWindows, .virtualMachine, .game, .disabled] {
            var rewriter = MouseSelectionRewriter(), config = configuration()
            config.recipients[200] = ApplicationContext(processID: 200, bundleID: "protected", mode: mode)
            #expect(!apply(try event(.leftMouseDown, target: 200), to: &rewriter, config: config))
        }
        var rewriter = MouseSelectionRewriter(), config = configuration()
        #expect(!apply(try event(.leftMouseDown, target: 0), to: &rewriter, config: config))
        #expect(!apply(try event(.leftMouseDown, target: 999), to: &rewriter, config: config))
        config.keyboardScope = .builtInAndApple834
        #expect(!apply(try event(.leftMouseDown), to: &rewriter, config: config))
        config.keyboardScope = .allKeyboards
        config.deviceInputs = [.init(identity: "native", experience: .nativeMac)]
        #expect(!apply(try event(.leftMouseDown), to: &rewriter, config: config))
        // Independent Windows remote sources remain usable with a native local keyboard.
        config.inputRouting = InputRoutingSnapshot(producers: [producer()])
        #expect(apply(try event(.leftMouseDown, pid: 42), to: &rewriter, config: config))
    }
    @Test func universalControlAndAllWindowsHIDUseDestinationPolicyButBridgeOutputNeverLoops() throws {
        var rewriter = MouseSelectionRewriter(), config = configuration()
        config.inputRouting = InputRoutingSnapshot(producers: [RemoteProducer(processID: 42, identity: "uc",
            session: 1, revision: 1, transport: .generic, confidence: .known, kind: .universalControl)])
        #expect(apply(try event(.leftMouseDown, pid: 42), to: &rewriter, config: config))
        config.physicalBackend = .deviceHID
        let click = try event(.leftMouseDown)
        #expect(apply(click, to: &rewriter, config: config))
        #expect(!apply(click, to: &rewriter, config: config))
    }
}
