/// Input-thread confined, fixed 16 streams for remote and Universal Control sources.
public struct RemoteSourceRouter: Sendable {
    private struct Stream: Sendable {
        var producer: RemoteProducer
        var stateID: Int64
        var processor = KeyboardEventProcessor()
        var frame = SourceWorkGate()
        var fresh = true
        var appSwitchHeld = false
        var appSwitchKey: UInt16 = 55
        var issuedFinderCut = false
        var lastEventAt: Double = 0
        var idleDeadline: Double { lastEventAt + 60 }
        var hasHeldInput: Bool {
            processor.activePressCount > 0 || !processor.modifiers.aggregate.isEmpty || appSwitchHeld
        }
        mutating func revokeWork() {
            frame.invalidate()
            frame = SourceWorkGate()
            issuedFinderCut = false
        }
    }
    private var slots = [Stream?](repeating: nil, count: 16)
    private var snapshot = InputRoutingSnapshot()
    private var configuration = SourceTranslationConfiguration()
    public private(set) var processedCount: UInt64 = 0, translatedCount: UInt64 = 0
    public init() {}
    /// Only sampled for opt-in diagnostics. Never substitute the host keyboard.
    public func diagnosticState(for evidence: InputOriginEvidence) -> (waiting: Bool, synchronized: Bool)? {
        guard let i = slots.firstIndex(where: { $0?.producer.processID == evidence.processID &&
            $0?.stateID == evidence.stateID && $0?.producer.work.isCurrent == true }),
              let stream = slots[i] else { return nil }
        return (stream.processor.isAwaitingNeutral, stream.processor.modifiers.synchronized)
    }
    public var nextExpiry: Double? {
        var deadline: Double?
        for slot in slots {
            guard let stream = slot, stream.hasHeldInput else { continue }
            let candidate = stream.idleDeadline
            deadline = min(deadline ?? candidate, candidate)
        }
        return deadline
    }
    /// Mixed pointer flags may include keys held on another keyboard. Only
    /// consume the synchronized state of this exact, still-live keyboard stream.
    public func pointerModifiers(for evidence: InputOriginEvidence, now: Double) -> Modifiers? {
        guard !evidence.ownEvent, let index = slots.firstIndex(where: {
            $0?.producer.processID == evidence.processID && $0?.stateID == evidence.stateID
        }), let stream = slots[index], stream.producer.kind == .remote,
              stream.producer.work.isCurrentWithoutWaiting, stream.frame.isCurrentWithoutWaiting,
              now >= stream.lastEventAt, now < stream.idleDeadline,
              !stream.processor.isAwaitingNeutral, stream.processor.modifiers.synchronized else { return nil }
        return stream.processor.modifiers.aggregate
    }
    public func hasNativeAppSwitchSession(_ evidence: InputOriginEvidence, now: Double) -> Bool {
        configuration.enabled && slots.contains {
            guard let stream = $0 else { return false }
            return stream.producer.processID == evidence.processID && stream.stateID == evidence.stateID &&
                stream.appSwitchHeld && stream.producer.work.isCurrent && stream.frame.isCurrent &&
                now >= stream.lastEventAt && now < stream.idleDeadline
        }
    }
    public mutating func update(_ snapshot: InputRoutingSnapshot, configuration: SourceTranslationConfiguration,
                                preservingModifiersOnAppChange: Bool = false,
                                release: (UInt16, Modifiers, Int32) -> Void = { _,_,_ in }) {
        // Stable key-edge ticks deliver the same immutable values. No stream,
        // frame or output can change here until either input actually changes.
        guard self.snapshot != snapshot || self.configuration != configuration else { return }
        var normalized = configuration
        normalized.context = self.configuration.context; normalized.generation = self.configuration.generation
        normalized.layoutSupported = self.configuration.layoutSupported
        let continuous = preservingModifiersOnAppChange && normalized == self.configuration
        for i in slots.indices {
            guard var stream = slots[i] else { continue }
            let replacement = snapshot.producers.first { $0.processID == stream.producer.processID }
            if replacement != stream.producer || self.configuration != configuration {
                let neutralPreferenceChange = self.configuration == configuration && configuration.enabled &&
                    replacement?.identity == stream.producer.identity &&
                    replacement?.independentFlags == stream.producer.independentFlags &&
                    replacement?.confidence == stream.producer.confidence &&
                    (replacement?.semantics != stream.producer.semantics ||
                     replacement?.transport != stream.producer.transport ||
                     replacement?.work !== stream.producer.work) &&
                    !stream.appSwitchHeld && !stream.processor.isAwaitingNeutral &&
                    stream.processor.modifiers.synchronized && stream.processor.modifiers.aggregate.isEmpty &&
                    stream.processor.activePressCount == 0
                stream.processor.drainTranslatedReleases(release)
                if stream.appSwitchHeld { release(stream.appSwitchKey, [], self.configuration.context.processID); stream.appSwitchHeld = false }
                // Keep the same producer's physical edges, but cancel every old
                // action token and retain drained presses as suppressed tombstones.
                let preserve = continuous && replacement == stream.producer
                if !preserve { stream.processor.invalidate() }
                stream.revokeWork()
                // A changed source session also invalidates detached AX/screenshot work immediately.
                if replacement?.work !== stream.producer.work { stream.producer.work.invalidate() }
                guard let replacement, replacement.session == stream.producer.session,
                      replacement.kind == stream.producer.kind else { slots[i] = nil; continue }
                stream.producer = replacement
                configure(&stream.processor, producer: replacement, config: configuration, preservingModifiers: preserve)
                if neutralPreferenceChange { stream.processor.reconcileNeutralHardware() }
                slots[i] = stream
            }
        }
        self.snapshot = snapshot; self.configuration = configuration
    }
    public mutating func invalidate(release: (UInt16, Modifiers, Int32) -> Void = { _,_,_ in }) {
        for i in slots.indices where slots[i] != nil {
            slots[i]!.processor.drainTranslatedReleases(release)
            if slots[i]!.appSwitchHeld { release(slots[i]!.appSwitchKey, [], configuration.context.processID); slots[i]!.appSwitchHeld = false }
            slots[i]!.processor.invalidate(); slots[i]!.revokeWork()
        }
    }
    private func configure(_ processor: inout KeyboardEventProcessor, producer: RemoteProducer, config: SourceTranslationConfiguration,
                           preservingModifiers: Bool = false) {
        var context = config.context
        if producer.kind != .universalControl, producer.semantics == .macOS || producer.semantics == .alreadyTranslated {
            context.clipboardOnly = true
        }
        processor.configure(context: context, enabled: config.enabled &&
                                (producer.kind != .universalControl || config.universalControlEnabled),
                            layoutSupported: config.layoutSupported, controlsEnabled: false,
                            finderEnabled: config.finderEnabled, finderPermanentDeleteEnabled: config.finderPermanentDeleteEnabled,
                            textNavigationEnabled: config.textNavigationEnabled, altF4Enabled: config.altF4Enabled,
                            windowsKeyModifier: .option, winRunEnabled: config.winRunEnabled,
                            winSettingsEnabled: config.winSettingsEnabled, winTaskViewEnabled: config.winTaskViewEnabled,
                            nativeAppSwitchEnabled: true, screenshotEnabled: config.screenshotEnabled, printScreen: config.printScreen,
                            preservingModifiersOnAppChange: preservingModifiers)
    }
    /// Conservative loss guard: only this producer's translated outputs are released.
    /// Reuses lifecycle observation; no extra polling timer or global physical-key reset.
    public mutating func expire(at now: Double, release: (UInt16, Modifiers, Int32) -> Void) {
        for i in slots.indices where slots[i] != nil {
            guard now >= slots[i]!.idleDeadline, slots[i]!.hasHeldInput else { continue }
            expireHeldInput(at: i, now: now, release: release)
        }
    }
    private mutating func expireHeldInput(at index: Int, now: Double,
        release: (UInt16, Modifiers, Int32) -> Void) {
        slots[index]!.processor.drainTranslatedReleases(release)
        if slots[index]!.appSwitchHeld {
            release(slots[index]!.appSwitchKey, [], configuration.context.processID)
            slots[index]!.appSwitchHeld = false
        }
        let independent = configuration.enabled && slots[index]!.producer.hasVerifiedGoogleFlags
        slots[index]!.processor.expireRemoteSource(acceptsIndependentFlags: independent)
        slots[index]!.revokeWork()
        slots[index]!.fresh = !independent
        slots[index]!.lastEventAt = now
    }
    public mutating func process(_ original: KeyboardEvent, evidence: InputOriginEvidence, now: Double = 0,
        retire: (UInt16, Modifiers, Int32) -> Void = { _,_,_ in }) -> RoutedInputDecision {
        guard original.keyCode != KeyboardEventProcessor.powerKey else { return .init() }
        let producerIndex: Int
        switch snapshot.classify(evidence, physicalBackend: .deviceHID) {
        case .remote(let index): producerIndex = index
        case .universalControl:
            guard let index = snapshot.producers.firstIndex(where: { $0.processID == evidence.processID }) else { return .init() }
            producerIndex = index
        default: return .init()
        }
        let producer = snapshot.producers[producerIndex]
        guard producer.work.isCurrentWithoutWaiting else { return .init() }
        let existing = slots.firstIndex { $0?.producer == producer && $0?.stateID == evidence.stateID }
        let universalControl = producer.kind == .universalControl
        if existing == nil {
            // Unknown automatic sources are visible for calibration but never
            // occupy a translation stream or infer Windows clipboard shortcuts.
            if universalControl {
                guard configuration.enabled && configuration.universalControlEnabled else { return .init() }
            } else if producer.semantics == .automatic && !producer.allowsAutomaticWindowsRules {
                return .init()
            }
        }
        guard let index = existing ?? availableSlot() else { return .init() }
        if existing == nil {
            // A completed stream must not permanently occupy capacity. Revoke
            // only its detached work; other streams of the producer stay valid.
            slots[index]?.frame.invalidate()
            var stream = Stream(producer: producer, stateID: evidence.stateID)
            configure(&stream.processor, producer: producer, config: configuration)
            if universalControl || producer.hasVerifiedGoogleFlags {
                // These new streams carry their own flags. The first Ctrl
                // edge may have passed while the producer was being resolved.
                // Never reset a live press or a policy transition this way.
                stream.processor.reconcileNeutralHardware()
                stream.fresh = false
            }
            slots[index] = stream
        } else if now >= slots[index]!.idleDeadline {
            // Input can win the run-loop race with the expiry timer. Retire
            // the old pair before a repeat can extend the previous lease.
            if slots[index]!.hasHeldInput {
                expireHeldInput(at: index, now: now, release: retire)
            } else if slots[index]!.issuedFinderCut && original.finderMovePending {
                // A balanced X has no held key and therefore no expiry timer.
                // The same host PID/state does not prove user continuity after
                // an idle gap. Revoke this stream before even a modifier edge
                // can renew it. Do not discard the new chord or other streams.
                slots[index]!.revokeWork()
            }
        }
        if slots[index]!.processor.isStaleOwnedEdge(original) {
            // A retransmission is not fresh activity. It cannot extend a
            // shortcut, flip source-local flags or release the switcher.
            return .init(.suppress, validity: .init(producer: producer, frame: slots[index]!.frame))
        }
        var event = original
        let independentFlags = producer.independentFlags || universalControl
        slots[index]!.lastEventAt = now
        if !universalControl, event.phase == .flagsChanged, let side = event.modifierSide {
            // Trusted source-local flags describe state and can repeat. Only
            // generic mixed-source transports need the historical edge fallback.
            let groupPresent = event.modifiers.contains(side.group)
            let down = event.modifierDown ?? (groupPresent &&
                (independentFlags || !slots[index]!.processor.modifiers.isDown(side)))
            event.modifierDown = down
            if !independentFlags {
                var ownFlags = slots[index]!.processor.modifiers.aggregate
                if down { ownFlags.insert(side.group) }
                else if !slots[index]!.processor.modifiers.isDown(side.peer) { ownFlags.remove(side.group) }
                event.modifiers = ownFlags
            }
            if slots[index]!.fresh && down && event.modifiers.subtracting(.fn) == side.group {
                slots[index]!.processor.reconcileNeutralHardware(); slots[index]!.fresh = false
            }
        } else if !universalControl, independentFlags {
            slots[index]!.processor.reconcileIndependentSourceFlags(event.modifiers)
        } else if !universalControl {
            // Aggregate CG flags may include local/other sources. An explicit generic
            // override trusts this PID's modifier edges, never another keyboard's flags.
            event.modifiers = slots[index]!.processor.modifiers.aggregate
        }
        if !universalControl {
            // Mixed-source flags cannot enable a shortcut, but an explicit Command
            // must still protect a native chord if its modifier edge was missed.
            if producer.semantics != .windows && original.modifiers.contains(.command) && !event.modifiers.contains(.command) {
                event.allowsTranslation = false
            }
            event.allowsTranslation = event.allowsTranslation && allowsTranslation(event, from: producer)
        }
        if universalControl, slots[index]!.fresh, event.phase == .flagsChanged, let side = event.modifierSide,
           event.modifierDown == true, event.modifiers.subtracting(.fn) == side.group {
            slots[index]!.processor.reconcileNeutralHardware(); slots[index]!.fresh = false
        }
        var decision = universalControl ? slots[index]!.processor.processIndependentSource(event, retire: retire) :
            slots[index]!.processor.process(event, retire: retire)
        if case .action(.finder(.cut), _) = decision, !universalControl {
            slots[index]!.issuedFinderCut = true
        } else if !original.finderMovePending {
            slots[index]!.issuedFinderCut = false
        }
        processedCount &+= 1
        if event.phase == .down && !event.isRepeat {
            if case .rewrite = decision { translatedCount &+= 1 }
            else if case .action = decision { translatedCount &+= 1 }
        }
        if case .rewrite(_, _, "windows.nativeAppSwitch") = decision, event.phase == .down {
            if !slots[index]!.appSwitchHeld {
                let state = slots[index]!.processor.modifiers
                slots[index]!.appSwitchKey = state.isDown(.rightCommand) && !state.isDown(.leftCommand) ? 54 : 55
            }
            slots[index]!.appSwitchHeld = true
        }
        if slots[index]!.appSwitchHeld {
            let flags = event.modifiers
            if event.phase == .flagsChanged {
                let key = event.modifierSide?.group == .command ? slots[index]!.appSwitchKey : event.keyCode
                decision = .rewrite(keyCode: key, modifiers: flags, ruleID: "windows.nativeAppSwitch.modifier")
            } else if decision == .passThrough {
                decision = .rewrite(keyCode: event.keyCode, modifiers: flags, ruleID: "windows.nativeAppSwitch.held")
            }
            if !event.modifiers.contains(.command) { slots[index]!.appSwitchHeld = false }
        }
        return .init(decision, validity: .init(producer: producer, frame: slots[index]!.frame))
    }
    private func allowsTranslation(_ event: KeyboardEvent, from producer: RemoteProducer) -> Bool {
        switch producer.semantics {
        case .windows: return true
        case .macOS, .alreadyTranslated:
            return ClipboardShortcutPolicy.isClipboardInput(key: event.keyCode, modifiers: event.modifiers)
        case .automatic:
            guard producer.allowsAutomaticWindowsRules else { return false }
            // These Google-host chords have no native Mac shortcut meaning. Keep
            // ordinary Command shortcuts (and all Apple VNC Command input) native.
            let googleWindowsOnly = producer.transport == .googleRemoteDesktop &&
                event.modifiers == .command && (event.keyCode == 118 || event.keyCode == 105)
            // Raw Control and supported Option/Win chords may use Windows rules.
            // Already-Command shortcuts and Option text navigation remain native.
            // Apple's signed Screen Sharing host is a known incoming producer on the
            // receiving Mac. Give its raw Control chords the same Windows rules as
            // Google's host without requiring a per-Mac calibration setting.
            return googleWindowsOnly || ClipboardShortcutPolicy.isClipboardInput(key: event.keyCode, modifiers: event.modifiers) ||
                (!event.modifiers.contains(.command) && (event.modifiers.contains(.control) || event.modifiers.subtracting(.shift).isEmpty ||
                 RuleEngine.system.match(keyCode: event.keyCode, modifiers: event.modifiers) != nil ||
                 RuleEngine.systemExtras.match(keyCode: event.keyCode, modifiers: event.modifiers) != nil ||
                 WindowsScreenshotShortcuts.match(key: event.keyCode, modifiers: event.modifiers,
                    windowsKey: .option, printScreen: configuration.printScreen) != nil))
        }
    }
    private func availableSlot() -> Int? {
        var oldest: Int?
        for i in slots.indices {
            guard let stream = slots[i] else { return i }
            // Live presses and policy-transition tombstones hold a stream until
            // release. Once it expires, the stream can be reused.
            guard !stream.hasHeldInput else { continue }
            if oldest == nil || stream.lastEventAt < slots[oldest!]!.lastEventAt { oldest = i }
        }
        return oldest
    }
    public mutating func rejectAction(keyCode: UInt16, evidence: InputOriginEvidence) {
        guard let index = slots.firstIndex(where: { $0?.producer.processID == evidence.processID && $0?.stateID == evidence.stateID }) else { return }
        slots[index]!.processor.rejectAction(keyCode: keyCode)
    }
    public mutating func fallbackForRejectedClipboardAction(keyCode: UInt16, evidence: InputOriginEvidence) -> EventDecision? {
        guard let index = slots.firstIndex(where: { $0?.producer.processID == evidence.processID && $0?.stateID == evidence.stateID }) else { return nil }
        return slots[index]!.processor.fallbackForRejectedClipboardAction(keyCode: keyCode)
    }
}
