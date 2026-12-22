/// Input-thread confined in production; a deterministic value type in tests.
/// No synthetic modifier ownership exists in this first release.
public struct KeyboardEventProcessor: Sendable {
    private struct Press: Sendable {
        var rule: ShortcutRule?
        var contextPID: Int32
        var contextBundle: String
        var contextMode: ApplicationMode
        var suppress: Bool
        var repeatSuppressed = false
        var outputModifiers: Modifiers = []
        var releaseDrained = false
        var downFlags: Modifiers = []
        var timestamp: UInt64 = 0
        var lastRepeatTimestamp: UInt64 = 0
        var physicalCheckAt: Double?
        var observedUp = false

        /// A held V must never acquire Option and become Finder's Move, or
        /// a held Z acquire Shift and turn Undo into Redo. Selection and
        /// reversing the native switcher deliberately allow adding Shift.
        func acceptsRepeatFlags(_ flags: Modifiers, rule: ShortcutRule) -> Bool {
            if flags == downFlags { return true }
            guard !downFlags.contains(.shift), flags == downFlags.union(.shift) else { return false }
            if rule.id == "windows.nativeAppSwitch" { return true }
            guard rule.isTextNavigation else { return false }
            switch rule.input.keyCode {
            case 115, 119, 123...126: return true
            default: return false
            }
        }
    }
    /// At most one finished, dated shortcut per key in this input stream.
    /// An ordinary keystroke never creates a record. A genuinely new down
    /// supersedes it, including an undated or native Command press.
    private struct FinishedShortcut: Sendable {
        let down: UInt64
        let up: UInt64
        let flags: Modifiers

        func matches(_ event: KeyboardEvent) -> Bool {
            guard event.timestamp != 0 else { return false }
            if event.phase == .up { return event.timestamp == up }
            if event.isRepeat { return down <= event.timestamp && event.timestamp <= up }
            return event.timestamp == down && event.modifiers == flags
        }
    }
    private var presses = [Press?](repeating: nil, count: 128)
    private var finished = [FinishedShortcut?](repeating: nil, count: 128)
    private var expiredPresses: (low: UInt64, high: UInt64) = (0, 0)
    public private(set) var nextPhysicalCheck: Double?
    public static let physicalReleaseDelay = 3.0
    public static let releaseConfirmationDelay = 0.1
    public static let powerKey: UInt16 = 127
    private var context = ApplicationContext()
    private var enabled = false
    private var layoutSupported = false
    private var controlsEnabled = true
    private var finderEnabled = false
    private var finderPermanentDeleteEnabled = false
    private var textNavigationEnabled = true
    private var altF4Enabled = false
    private var windowsKeyModifier: WindowsKeyModifier = .option
    private var winRunEnabled = false
    private var winSettingsEnabled = false
    private var winTaskViewEnabled = false
    private var nativeAppSwitchEnabled = false
    private var screenshotEnabled = false
    private var printScreen: PrintScreenBehavior = .snipping
    public private(set) var manualPassThrough = false
    private var awaitingNeutral = true
    private var observedNeutralEdge = false
    private var pressCount = 0
    public private(set) var modifiers = ModifierStateMachine()
    public private(set) var processedCount: UInt64 = 0
    public private(set) var translatedCount: UInt64 = 0
    public private(set) var rules = RuleEngine.windows
    public var activePressCount: Int { pressCount }
    public var isAwaitingNeutral: Bool { awaitingNeutral }
    public init() {
        _ = RuleEngine.clipboard; _ = RuleEngine.terminalClipboard
        _ = RuleEngine.textNavigation; WindowsShortcutExtensions.prepare()
    }

    public mutating func configure(context newContext: ApplicationContext, enabled: Bool,
                                   layoutSupported: Bool, controlsEnabled: Bool = true,
                                   finderEnabled: Bool = false,
                                   finderPermanentDeleteEnabled: Bool = false,
                                   textNavigationEnabled: Bool = true,
                                   altF4Enabled: Bool = false,
                                   windowsKeyModifier: WindowsKeyModifier = .option,
                                   winRunEnabled: Bool = false,
                                   winSettingsEnabled: Bool = false,
                                   winTaskViewEnabled: Bool = false,
                                   nativeAppSwitchEnabled: Bool = false,
                                   screenshotEnabled: Bool = false,
                                   printScreen: PrintScreenBehavior = .snipping,
                                   preservingModifiersOnAppChange: Bool = false) {
        let changedContext = context.processID != newContext.processID || newContext.replacesProcess(context) ||
            context.bundleID != newContext.bundleID || context.mode != newContext.mode ||
            context.isBrowser != newContext.isBrowser || context.clipboardOnly != newContext.clipboardOnly
        if changedContext {
            // Once a focus transaction ends, returning to the same PID must not revive it.
            for i in presses.indices where presses[i]?.rule != nil { presses[i]?.suppress = true }
        }
        let changedPolicy = self.enabled != enabled ||
            self.controlsEnabled != controlsEnabled ||
            self.finderEnabled != finderEnabled ||
            self.finderPermanentDeleteEnabled != finderPermanentDeleteEnabled ||
            self.textNavigationEnabled != textNavigationEnabled || self.altF4Enabled != altF4Enabled ||
            self.windowsKeyModifier != windowsKeyModifier ||
            self.winRunEnabled != winRunEnabled || self.winSettingsEnabled != winSettingsEnabled ||
            self.winTaskViewEnabled != winTaskViewEnabled || self.nativeAppSwitchEnabled != nativeAppSwitchEnabled ||
            self.screenshotEnabled != screenshotEnabled || self.printScreen != printScreen
        let continuousContext = preservingModifiersOnAppChange && enabled &&
            modifiers.synchronized && !awaitingNeutral && context.processID > 0 && newContext.processID > 0
        if changedPolicy || (changedContext && !continuousContext) {
            awaitingNeutral = true
        }
        context = newContext; self.enabled = enabled; self.layoutSupported = layoutSupported
        self.controlsEnabled = controlsEnabled; self.finderEnabled = finderEnabled
        self.finderPermanentDeleteEnabled = finderPermanentDeleteEnabled
        self.textNavigationEnabled = textNavigationEnabled; self.altF4Enabled = altF4Enabled
        self.windowsKeyModifier = windowsKeyModifier
        self.winRunEnabled = winRunEnabled; self.winSettingsEnabled = winSettingsEnabled
        self.winTaskViewEnabled = winTaskViewEnabled
        self.nativeAppSwitchEnabled = nativeAppSwitchEnabled
        self.screenshotEnabled = screenshotEnabled; self.printScreen = printScreen
    }

    public mutating func resumeManualPassThrough() { manualPassThrough = false; invalidate() }
    /// If the bounded action mailbox rejects a down, preserve its original down/up pair.
    public mutating func rejectAction(keyCode: UInt16) {
        guard keyCode < 128, presses[Int(keyCode)]?.rule?.action != nil else { return }
        presses[Int(keyCode)]?.rule = nil
        presses[Int(keyCode)]?.suppress = false
    }
    /// A busy Finder action lane must not turn paste into an unhandled Ctrl+V.
    /// Keep the fallback down/repeat/up in the same native Command key pair.
    public mutating func fallbackForRejectedClipboardAction(keyCode: UInt16) -> EventDecision? {
        guard keyCode < 128, let press = presses[Int(keyCode)], let action = press.rule?.action else { return nil }
        switch action {
        case .finder(.copy), .finder(.cut), .finder(.paste), .terminalCopyOrInterrupt: break
        default: return nil
        }
        let canonical: UInt16
        switch action {
        case .finder(.paste): canonical = 9
        case .finder(.cut): canonical = 7
        default: canonical = 8
        }
        guard let original = press.rule else { return nil }
        guard let fallback = RuleEngine.clipboard.match(keyCode: canonical, modifiers: .control) else { return nil }
        let rule = ShortcutRule(id: fallback.id, input: original.input,
            output: .init(keyCode: canonical, modifiers: .command))
        presses[Int(keyCode)]?.rule = rule
        presses[Int(keyCode)]?.suppress = false
        presses[Int(keyCode)]?.outputModifiers = .command
        return .rewrite(keyCode: rule.output.keyCode, modifiers: .command, ruleID: rule.id)
    }
    /// Called on the input thread before policy changes. Retain tombstones so physical
    /// repeat/up cannot generate a second release or resurrect the old shortcut.
    public mutating func drainTranslatedReleases(_ release: (UInt16, Modifiers, Int32) -> Void) {
        for i in presses.indices {
            guard let press = presses[i], let rule = press.rule, rule.action == nil, !press.releaseDrained else { continue }
            presses[i]?.releaseDrained = true; presses[i]?.suppress = true
            release(rule.output.keyCode, press.outputModifiers, press.contextPID)
        }
    }

    /// A gap makes retained presses tombstones, swallowing their later repeat/up.
    public mutating func invalidate() {
        awaitingNeutral = true
        observedNeutralEdge = false
        modifiers.invalidate()
        nextPhysicalCheck = nil
        for i in presses.indices where presses[i]?.rule != nil {
            presses[i]?.suppress = true
            presses[i]?.physicalCheckAt = nil
        }
    }

    private mutating func rememberExpired(_ index: Int) {
        if let press = presses[index], press.timestamp != 0 {
            // No up timestamp is known. The expiry bits handle late ups and
            // repeats, while the original down must not re-arm the shortcut.
            finished[index] = .init(down: press.timestamp, up: 0, flags: press.downFlags)
        }
        let bit = UInt64(1) << (index % 64)
        if index < 64 { expiredPresses.low |= bit }
        else { expiredPresses.high |= bit }
    }

    /// The old remote press can still send a late repeat or up, but no longer
    /// owns the key when the same source starts a fresh, non-repeating press.
    mutating func expireRemoteSource(acceptsIndependentFlags: Bool) {
        for index in presses.indices {
            guard let press = presses[index], press.rule != nil || press.suppress else { continue }
            rememberExpired(index)
        }
        reconcileNeutralHardware()
        // An authenticated, self-contained stream can start its next fresh
        // press with aggregate flags. The late-repeat/up bits above still apply.
        if !acceptsIndependentFlags { invalidate() }
    }

    /// A new or expired source can discard its entire ledger. A local modifier
    /// probe alone must never discard a held key's repeat/up pairing.
    public mutating func reconcileNeutralHardware() {
        if pressCount > 0 { for i in presses.indices { presses[i] = nil } }
        pressCount = 0
        nextPhysicalCheck = nil
        reconcileNeutralModifiers()
    }

    public mutating func reconcileNeutralModifiers() {
        // A lost up for an unmodified key must not keep the ledger busy
        // forever. Its repeat/up would pass through even without the record.
        // Preserve every live translated pair and swallow already-drained ups.
        if pressCount > 0 {
            for i in presses.indices {
                guard let press = presses[i] else { continue }
                if press.releaseDrained || (press.suppress && press.physicalCheckAt == nil &&
                    (press.rule == nil || press.rule?.action != nil)) {
                    rememberExpired(i)
                } else if press.rule != nil || press.suppress { continue }
                presses[i] = nil
                pressCount -= 1
            }
            if pressCount == 0 { nextPhysicalCheck = nil }
        }
        suppressRepeats(after: [])
        modifiers.reset(); awaitingNeutral = false; observedNeutralEdge = false
    }

    /// Only the local tap calls this after accepting a shortcut. No clock reads,
    /// polling or timers for ordinary typing, remote sources or device HID.
    public mutating func trackPhysicalShortcut(key: UInt16, now: Double) {
        let i = Int(key)
        guard i < presses.count, let press = presses[i], press.rule != nil,
              !press.releaseDrained, now.isFinite else { return }
        let deadline = now + Self.physicalReleaseDelay
        presses[i]?.physicalCheckAt = deadline
        presses[i]?.observedUp = false
        nextPhysicalCheck = min(nextPhysicalCheck ?? deadline, deadline)
    }

    /// The input run loop queries only keys we actually translated or consumed.
    /// Two separate up samples are required. A real hold or repeat postpones
    /// recovery. A policy drain or normal up must never produce another release.
    public mutating func checkPhysicalShortcuts(at now: Double, isDown: (UInt16) -> Bool,
        release: (UInt16, Modifiers, Int32) -> Void) {
        guard let first = nextPhysicalCheck, now >= first else { return }
        nextPhysicalCheck = nil
        for i in presses.indices {
            guard let press = presses[i], let rule = press.rule, !press.releaseDrained,
                  var deadline = press.physicalCheckAt else { continue }
            if now >= deadline {
                let down = isDown(UInt16(i))
                if !down && press.observedUp {
                    if rule.action == nil {
                        release(rule.output.keyCode, press.outputModifiers, press.contextPID)
                    }
                    rememberExpired(i)
                    presses[i] = nil
                    pressCount -= 1
                    continue
                }
                presses[i]?.observedUp = !down
                deadline = now + (down ? Self.physicalReleaseDelay : Self.releaseConfirmationDelay)
                presses[i]?.physicalCheckAt = deadline
            }
            nextPhysicalCheck = min(nextPhysicalCheck ?? deadline, deadline)
        }
    }

    public mutating func reconcileIndependentSourceFlags(_ value: Modifiers) {
        modifiers.synchronizeAggregate(value.subtracting(.fn))
        suppressRepeats(after: value)
        if value.isEmpty && pressCount == 0 { awaitingNeutral = false }
    }

    private mutating func suppressRepeats(after value: Modifiers) {
        // Modifier edges vastly outnumber held translated keys. Avoid scanning
        // 128 empty press slots on every edge and independent-source key down.
        guard pressCount > 0 else { return }
        for i in presses.indices {
            if let held = presses[i], let rule = held.rule, !held.repeatSuppressed,
               !held.acceptsRepeatFlags(value, rule: rule) {
                presses[i]?.repeatSuppressed = true
            }
        }
    }

    /// Inspect stale edges before source-local flag reconciliation so a
    /// delayed event cannot change the modifiers of a newer press. An up
    /// only needs to follow its original down, even if a repeat arrived early.
    func isStaleOwnedEdge(_ event: KeyboardEvent) -> Bool {
        guard event.phase != .flagsChanged, event.keyCode < 128 else { return false }
        let index = Int(event.keyCode)
        if event.phase == .up || event.isRepeat {
            let word = index < 64 ? expiredPresses.low : expiredPresses.high
            if word & (UInt64(1) << (index % 64)) != 0 { return true }
        }
        guard let held = presses[index] else { return finished[index]?.matches(event) == true }
        guard event.timestamp != 0, held.rule != nil || held.suppress else { return false }
        if event.phase == .up { return event.timestamp < held.timestamp }
        return event.timestamp <= max(held.timestamp, held.lastRepeatTimestamp)
    }

    /// A transport whose flags describe its own state, including its modifier edges.
    public mutating func processIndependentSource(_ event: KeyboardEvent,
        retire: (UInt16, Modifiers, Int32) -> Void = { _,_,_ in }) -> EventDecision {
        guard !event.isOwnEvent, event.keyCode != Self.powerKey else { return .passThrough }
        if isStaleOwnedEdge(event) { return .suppress }
        // Observe a real side before filling missing groups from aggregate flags;
        // otherwise a first Right Option down fabricates an extra Left Option.
        if event.phase != .flagsChanged { reconcileIndependentSourceFlags(event.modifiers) }
        let decision = process(event, retire: retire)
        if event.phase == .flagsChanged { reconcileIndependentSourceFlags(event.modifiers) }
        return decision
    }

    public mutating func process(_ event: KeyboardEvent,
        retire: (UInt16, Modifiers, Int32) -> Void = { _,_,_ in }) -> EventDecision {
        if event.isOwnEvent || event.keyCode == Self.powerKey { return .passThrough }
        processedCount &+= 1
        if event.phase == .flagsChanged {
            if let side = event.modifierSide, let down = event.modifierDown {
                modifiers.observe(side, down: down, aggregate: event.modifiers)
                if !modifiers.synchronized { awaitingNeutral = true }
            }
            observedNeutralEdge = event.modifiers.isEmpty && modifiers.aggregate.isEmpty
            // End repeats as soon as any trigger modifier is released. A later modifier
            // press must not revive the held shortcut; retain its translated key-up pair.
            suppressRepeats(after: event.modifiers)
            if event.modifiers.isEmpty && activePressCount == 0 {
                modifiers.reset(); awaitingNeutral = false
            }
            return .passThrough
        }
        guard event.keyCode < 128 else { return .passThrough }
        let index = Int(event.keyCode)
        if isStaleOwnedEdge(event) { return .suppress }

        if let old = presses[index] {
            if event.timestamp != 0, event.timestamp < old.timestamp { return .suppress }
            if event.phase == .down, event.isRepeat, event.timestamp != 0, old.rule != nil || old.suppress {
                presses[index]?.lastRepeatTimestamp = event.timestamp
            }
            if event.phase == .down && !event.isRepeat {
                // Re-delivery of the same event is not an autorepeat. A later
                // OS down or an intervening trigger edge starts a new press.
                let dated = old.timestamp != 0 && event.timestamp != 0
                let independentEdge = dated ? event.timestamp > old.timestamp :
                    (old.downFlags != event.modifiers || old.repeatSuppressed || old.releaseDrained)
                guard independentEdge else {
                    return old.rule == nil && !old.suppress && !dated ? .passThrough : .suppress
                }
                if let rule = old.rule, rule.action == nil, !old.releaseDrained {
                    retire(rule.output.keyCode, old.outputModifiers, old.contextPID)
                }
                presses[index] = nil; pressCount -= 1
            }
        }
        // Pairing takes precedence over new policy decisions, including pause.
        if let press = presses[index] {
            if event.phase == .up {
                if (press.rule != nil || press.suppress), press.timestamp != 0 {
                    finished[index] = .init(down: press.timestamp, up: event.timestamp, flags: press.downFlags)
                }
                presses[index] = nil; pressCount -= 1
                if pressCount == 0 { nextPhysicalCheck = nil }
                if pressCount == 0, observedNeutralEdge, event.modifiers.isEmpty, modifiers.aggregate.isEmpty {
                    modifiers.reset(); awaitingNeutral = false; observedNeutralEdge = false
                }
            }
            if press.suppress { return .suppress }
            guard let rule = press.rule else { return .passThrough }
            if press.contextPID != context.processID || press.contextBundle != context.bundleID ||
                press.contextMode != context.mode {
                // Never replay an old local chord into the newly focused remote/client app.
                return .suppress
            }
            // A repeat is stopped during pause/recovery. Release still pairs with its down.
            if event.phase == .down {
                // A missed flagsChanged edge or a newly denied policy must
                // also end repeats until a genuinely new down.
                if !event.allowsTranslation || !press.acceptsRepeatFlags(event.modifiers, rule: rule) {
                    presses[index]?.repeatSuppressed = true
                    return .suppress
                }
                let clipboard = ClipboardShortcutPolicy.isClipboardInput(key: event.keyCode, modifiers: rule.input.modifiers)
                if press.repeatSuppressed || !enabled || (!layoutSupported && !clipboard) || manualPassThrough { return .suppress }
            }
            return rewrite(event, rule: rule)
        }
        guard event.phase == .down else { return .passThrough }
        if event.isRepeat { return .passThrough }
        // Only a fresh down can take ownership after an expired pair. A
        // delayed up followed by another delayed repeat is still stale.
        if finished[index] != nil { finished[index] = nil }
        let expiredBit = UInt64(1) << (index % 64)
        if index < 64 { expiredPresses.low &= ~expiredBit }
        else { expiredPresses.high &= ~expiredBit }
        defer {
            presses[index]?.timestamp = event.timestamp
            presses[index]?.downFlags = event.modifiers
        }

        // Flags and side history are independent evidence. A missed flagsChanged event
        // must not silently enable a translation on an untrusted physical state.
        if event.modifiers.subtracting(.fn) != modifiers.aggregate {
            modifiers.invalidate()
            awaitingNeutral = true; observedNeutralEdge = false
        }

        // Reserved emergency pause, even in a protected application. Never consumes modifiers.
        if controlsEnabled && event.keyCode == 35 && event.modifiers == [.control, .option, .command] {
            presses[index] = Press(rule: nil, contextPID: context.processID,
                                   contextBundle: context.bundleID, contextMode: context.mode, suppress: true)
            pressCount += 1
            enabled = false; awaitingNeutral = true
            return .emergencyPause
        }
        // Reserved in all application profiles, like rule #1 in the supplied file.
        if controlsEnabled && modifiers.synchronized && event.keyCode == 35 && event.modifiers == .option &&
            modifiers.isDown(.rightOption) && !modifiers.isDown(.leftOption) {
            presses[index] = Press(rule: nil, contextPID: context.processID,
                                   contextBundle: context.bundleID, contextMode: context.mode, suppress: true)
            pressCount += 1
            manualPassThrough.toggle(); invalidate()
            return .togglePassThrough
        }
        if event.modifiers.isEmpty && activePressCount == 0 && modifiers.synchronized { awaitingNeutral = false }

        let canTranslate = event.allowsTranslation && enabled && !manualPassThrough && !awaitingNeutral && modifiers.synchronized
        let clipboard = canTranslate ? ClipboardShortcutPolicy.match(key: event.keyCode, modifiers: event.modifiers,
            context: context, finderEnabled: finderEnabled, finderMovePending: event.finderMovePending) : nil
        let rule = clipboard ?? (canTranslate && layoutSupported && !context.clipboardOnly ? match(event) : nil)
        presses[index] = Press(rule: rule, contextPID: context.processID,
                               contextBundle: context.bundleID, contextMode: context.mode, suppress: false)
        pressCount += 1
        guard let rule else { return .passThrough }
        if case .rewrite(_, let flags, _) = rewrite(event, rule: rule) { presses[index]?.outputModifiers = flags }
        translatedCount &+= 1
        if let action = rule.action {
            presses[index]?.suppress = true
            return .action(action, ruleID: rule.id)
        }
        return rewrite(event, rule: rule)
    }

    private func match(_ event: KeyboardEvent) -> ShortcutRule? {
        // Terminal shares the full local Windows rules; keep its explicit interrupt chord.
        if context.mode == .terminal,
           let terminal = RuleEngine.terminalClipboard.match(keyCode: event.keyCode, modifiers: event.modifiers) {
            return terminal
        }
        // Remote/VM/game protections precede every local action, not only Ctrl shortcuts.
        guard context.mode.allowsTranslation else { return nil }
        if nativeAppSwitchEnabled && event.keyCode == 48 && event.modifiers.subtracting(.shift) == windowsKeyModifier.altFlag {
            return ShortcutRule(id: "windows.nativeAppSwitch", input: .init(keyCode: 48, modifiers: event.modifiers),
                                output: .init(keyCode: 48, modifiers: Modifiers.command.union(event.modifiers.intersection(.shift))))
        }
        if screenshotEnabled, let kind = WindowsScreenshotShortcuts.match(key: event.keyCode, modifiers: event.modifiers,
                                                                         windowsKey: windowsKeyModifier, printScreen: printScreen) {
            return ShortcutRule(id: "windows.screenshot", input: .init(keyCode: event.keyCode, modifiers: event.modifiers),
                                output: .init(keyCode: event.keyCode, modifiers: []), action: .screenshot(kind))
        }
        let systemRules = RuleEngine.system
        if let system = systemRules.match(keyCode: event.keyCode, modifiers: event.modifiers),
           event.modifiers != windowsKeyModifier.flag ||
           (modifiers.isDown(.leftOption) &&
            !modifiers.isDown(.rightOption)) {
            return system
        }
        guard context.mode.allowsTranslation else { return nil }
        let extraRules = RuleEngine.systemExtras
        if event.modifiers == windowsKeyModifier.flag,
           modifiers.isDown(.leftOption),
           !modifiers.isDown(.rightOption),
           let extra = extraRules.match(keyCode: event.keyCode, modifiers: event.modifiers) {
            switch extra.id {
            case "windows.winR" where winRunEnabled: return extra
            case "windows.winI" where winSettingsEnabled: return extra
            case "windows.winTab" where winTaskViewEnabled: return extra
            default: break
            }
        }
        if altF4Enabled && event.keyCode == 118 && event.modifiers == windowsKeyModifier.altFlag {
            return WindowsCompatibilityRules.altF4Command
        }
        if context.bundleID == "com.apple.finder" {
            if finderEnabled {
                if let extra = WindowsShortcutExtensions.finderRule(key: event.keyCode, modifiers: event.modifiers) { return extra }
                let finderRules = RuleEngine.finderCommandAlt
                if let rule = finderRules.match(keyCode: event.keyCode, modifiers: event.modifiers) {
                    return rule
                }
                if let rule = RuleEngine.finderExtras.match(keyCode: event.keyCode, modifiers: event.modifiers) {
                    if rule.action == .finder(.permanentDelete) && !finderPermanentDeleteEnabled { return nil }
                    return rule
                }
                if textNavigationEnabled {
                    if let extra = TextNavigationPolicy.match(key: event.keyCode, modifiers: event.modifiers, context: context) { return extra }
                    if let general = rules.match(keyCode: event.keyCode, modifiers: event.modifiers),
                       Self.isTextNavigation(general) { return general }
                }
                return nil
            }
            // Keep the old, non-stateful fallback until Finder actions are enabled.
            if event.keyCode == 7 { return nil }
            return localRule(event)
        }
        if let extra = WindowsShortcutExtensions.browserRule(key: event.keyCode, modifiers: event.modifiers, context: context) { return extra }
        if let browser = WindowsShortcutExtensions.legacyBrowserRule(key: event.keyCode, modifiers: event.modifiers, context: context) {
            return browser
        }
        return localRule(event)
    }

    private func localRule(_ event: KeyboardEvent) -> ShortcutRule? {
        if textNavigationEnabled, let rule = TextNavigationPolicy.match(key: event.keyCode, modifiers: event.modifiers, context: context) { return rule }
        if let rule = WindowsShortcutExtensions.generalRule(key: event.keyCode, modifiers: event.modifiers, context: context) { return rule }
        let rule = rules.match(keyCode: event.keyCode, modifiers: event.modifiers)
        if !textNavigationEnabled, let rule, Self.isTextNavigation(rule) { return nil }
        return rule
    }

    private static func isTextNavigation(_ rule: ShortcutRule) -> Bool {
        rule.isTextNavigation
    }

    private func rewrite(_ event: KeyboardEvent, rule: ShortcutRule) -> EventDecision {
        var outputModifiers = event.modifiers
        // Consume the actual input modifiers (Option navigation included), never rematch output.
        let trigger = rule.input.modifiers.subtracting(.shift)
        if trigger.isEmpty || event.modifiers.isSuperset(of: trigger) {
            outputModifiers.subtract(rule.input.modifiers)
            var added = rule.output.modifiers
            if rule.input.modifiers.contains(.shift) && !event.modifiers.contains(.shift) { added.remove(.shift) }
            outputModifiers.formUnion(added)
        }
        return .rewrite(keyCode: rule.output.keyCode, modifiers: outputModifiers, ruleID: rule.id)
    }
}
