import Testing
@testable import BridgeCore

struct DestinationSemanticsTests {
    @Test func explicitChromePassThroughIsTemporaryAndKeepsTheRegistryContextIntact() throws {
        let browser = ApplicationContext(processID: 17, bundleID: "com.google.Chrome", mode: .macOS, isBrowser: true)
        let session = try #require(ChromeRemotePassThrough(foreground: browser, uptime: 42))
        let guest = try #require(session.resolve(browser, uptime: 43, shortcutsEnabled: true))
        #expect(guest.mode == .remoteWindows)
        #expect(browser.mode == .macOS)
        #expect(session.resolve(browser, uptime: session.deadline, shortcutsEnabled: true) == nil)
        #expect(session.resolve(browser, uptime: 45, shortcutsEnabled: false) == nil)
        var other = browser
        other.processID = 18
        #expect(session.resolve(other, uptime: 44, shortcutsEnabled: true) == nil)
        other = browser
        other.bundleID = "com.apple.Safari"
        #expect(ChromeRemotePassThrough(foreground: other, uptime: 43) == nil)
        #expect(session.resolve(other, uptime: 44, shortcutsEnabled: true) == nil)
        #expect(ChromeRemotePassThrough(foreground: guest, uptime: 43) == nil)
        let actual = DestinationSemanticPolicy.context(target: 17, foreground: guest, recipients: [17: browser])
        #expect(actual == guest)
        var processor = KeyboardEventProcessor()
        for context in [browser, guest, browser] {
            processor.configure(context: context, enabled: true, layoutSupported: true)
            processor.reconcileNeutralHardware()
            processor.reconcileIndependentSourceFlags(.control)
            for key: UInt16 in [8, 7, 9, 0, 6] {
                let result = processor.process(.init(.down, keyCode: key, modifiers: .control))
                #expect((result == .passThrough) == (context.mode == .remoteWindows))
                _ = processor.process(.init(.up, keyCode: key, modifiers: .control))
            }
        }
    }

    @Test func unresolvedRemoteAndVMHelpersPassThroughUntilResolved() throws {
        let panel = ApplicationContext(processID: 20, bundleID: "local.panel", mode: .macOS)
        for mode: ApplicationMode in [.remoteWindows, .virtualMachine] {
            let guest = ApplicationContext(processID: 17, mode: mode)
            let unknown = try #require(DestinationSemanticPolicy.context(target: 20, foreground: guest, recipients: [:]))
            #expect(unknown.clipboardOnly && unknown.mode == mode)
            var processor = KeyboardEventProcessor()
            processor.configure(context: unknown, enabled: true, layoutSupported: true)
            processor.reconcileNeutralHardware()
            processor.reconcileIndependentSourceFlags(.control)
            #expect(processor.process(.init(.down, keyCode: 8, modifiers: .control)) == .passThrough)
            #expect(DestinationSemanticPolicy.context(target: 20, foreground: guest, recipients: [20: panel]) == panel)
        }
    }

    @Test func denyingHelperActionsPreservesOriginalPairsInsteadOfSwallowingLegacyChords() {
        for usage: UInt16 in [0x3b, 0x4c, 0x46] { // F2, Delete and Print Screen require actions.
            var hid = HIDTranslationEngine(); _ = hid.register(1)
            hid.configure(context: .init(processID: 1, bundleID: "com.apple.finder", mode: .macOS),
                layoutSupported: true, finderEnabled: true, screenshotEnabled: true, actionsEnabled: false)
            let action = hid.observe(device: 1, page: 7, usage: usage, down: true)
            var out = HIDOutput(); let first = hid.render(into: &out)
            #expect(action == nil && first && out.modifiers == 0 && out.keys.prefix(out.keyCount).contains(usage))
            _ = hid.observe(device: 1, page: 7, usage: usage, down: false)
            let released = hid.render(into: &out)
            #expect(released && out.isEmpty)
        }
    }

    @Test func perDeviceFinderRulesKeepKeyboardEquivalentsWithoutGrantingActions() {
        let chords: [(inputModifier: UInt16, inputKey: UInt16, outputKey: UInt16)] = [
            (0xe0, 0x17, 0x17), // Ctrl+T opens a tab.
            (0xe0, 0x08, 0x09), // Ctrl+E opens search with Command+F.
            (0xe3, 0x28, 0x0c), // Alt+Enter opens Get Info with Command+I.
            (0xe0, 0x1b, 0x1b), // Ctrl+X uses the usual edit chord without preparing a file move.
            (0xe0, 0x19, 0x19), // Ctrl+V remains the usual paste chord.
        ]
        for chord in chords {
            var hid = HIDTranslationEngine()
            let registered = hid.register(1)
            #expect(registered)
            hid.configure(context: .init(processID: 1, bundleID: "com.apple.finder", mode: .macOS),
                layoutSupported: true, finderEnabled: true, actionsEnabled: false)
            _ = hid.observe(device: 1, page: 7, usage: chord.inputModifier, down: true)
            let action = hid.observe(device: 1, page: 7, usage: chord.inputKey, down: true)
            var output = HIDOutput()
            let rendered = hid.render(into: &output)
            #expect(rendered)
            #expect(action == nil && output.modifiers == 8 && output.keys.prefix(output.keyCount).elementsEqual([chord.outputKey]))
            _ = hid.observe(device: 1, page: 7, usage: chord.inputKey, down: false)
            _ = hid.observe(device: 1, page: 7, usage: chord.inputModifier, down: false)
            let released = hid.render(into: &output)
            #expect(released && output.isEmpty)
        }
    }
    @Test func hidEncodesOnlyTheSystemChordsExplicitlyAssignedToIt() {
        for modifier in WindowsKeyModifier.allCases {
            for (key, output, flags): (UInt16, UInt16, UInt8) in [(0x2b,0x52,1), (0x15,0x2c,8), (0x0f,0x14,9)] {
                var hid = HIDTranslationEngine(); _ = hid.register(1)
                hid.configure(context: .init(processID: 1, bundleID: "com.apple.finder", mode: .macOS),
                    layoutSupported: true, finderEnabled: true, windowsKeyModifier: modifier,
                    winRunEnabled: true, winTaskViewEnabled: true, transportOnly: true)
                let win: UInt16 = 0xe2
                _ = hid.observe(device: 1, page: 7, usage: win, down: true)
                let action = hid.observe(device: 1, page: 7, usage: key, down: true)
                #expect(action == nil)
                var out = HIDOutput(); let first = hid.render(into: &out); #expect(first)
                #expect(out.modifiers == flags && out.keys.prefix(out.keyCount).contains(output))
                _ = hid.observe(device: 1, page: 7, usage: key, down: false)
                let released = hid.render(into: &out); #expect(released)
                #expect(out.modifiers == 4 && out.keyCount == 0)
            }
        }
    }
    @Test func sourceFinderCannotExecuteActionOrSuppressAKeyForTheOtherMac() {
        var hid = HIDTranslationEngine(); _ = hid.register(1)
        hid.configure(context: .init(processID: 1, bundleID: "com.apple.finder", mode: .macOS),
                      layoutSupported: true, finderEnabled: true, altF4Enabled: true,
                      windowsKeyModifier: .option, screenshotEnabled: true, transportOnly: true)
        _ = hid.observe(device: 1, page: 7, usage: 0xe0, down: true)
        let cut = hid.observe(device: 1, page: 7, usage: 0x1b, down: true)
        var out = HIDOutput(); let rendered = hid.render(into: &out)
        #expect(cut == nil && rendered && out.modifiers == 1 && out.keys.prefix(out.keyCount).contains(0x1b))
    }
    @Test func sourceAppAndLayoutChangesDoNotReleaseRawTransportHolds() {
        var hid = HIDTranslationEngine(); _ = hid.register(1)
        hid.configure(context: .init(processID: 1, bundleID: "com.apple.Terminal", mode: .terminal),
                      layoutSupported: false, finderEnabled: false, transportOnly: true)
        _ = hid.observe(device: 1, page: 7, usage: 0xe0, down: true)
        _ = hid.observe(device: 1, page: 7, usage: 6, down: true)
        hid.configure(context: .init(processID: 2, bundleID: "com.apple.universalcontrol", mode: .macOS),
                      layoutSupported: true, finderEnabled: true, transportOnly: true)
        var out = HIDOutput(); let rendered = hid.render(into: &out)
        #expect(rendered && out.modifiers == 1 && out.keys.prefix(out.keyCount).contains(6))
        hid.invalidate(); _ = hid.render(into: &out)
        #expect(out.isEmpty)
    }
    @Test func onlyAnnotatedDeliveryToThisMacAuthorizesDestinationSemantics() {
        #expect(DestinationSemanticPolicy.acceptsDelivery(target: 17, foreground: 17))
        #expect(!DestinationSemanticPolicy.acceptsDelivery(target: 0, foreground: 17))
        #expect(!DestinationSemanticPolicy.acceptsDelivery(target: 18, foreground: 17))
        #expect(!DestinationSemanticPolicy.acceptsDelivery(target: 17, foreground: 0))
    }
    @Test func globalScreenshotsAcceptMenuRecipientsWithoutChangingAppSemantics() {
        for kind: ScreenshotKind in [.region, .fullScreen, .fullScreenSave] {
            #expect(DestinationSemanticPolicy.acceptsScreenshotDelivery(target: 18, foreground: 17, kind: kind))
            #expect(DestinationSemanticPolicy.acceptsScreenshotDelivery(target: 17, foreground: 17, kind: kind))
        }
        #expect(!DestinationSemanticPolicy.acceptsDelivery(target: 18, foreground: 17))
        #expect(!DestinationSemanticPolicy.acceptsScreenshotDelivery(target: 18, foreground: 17, kind: .activeWindow))
        #expect(DestinationSemanticPolicy.acceptsScreenshotDelivery(target: 17, foreground: 17, kind: .activeWindow))
    }
    @Test func missingLocalDeliveryCannotCaptureTheUniversalControlSourceMac() {
        for kind in ScreenshotKind.allCases {
            for target: Int32 in [0, -1] {
                #expect(!DestinationSemanticPolicy.acceptsScreenshotDelivery(target: target, foreground: 17, kind: kind))
            }
            #expect(!DestinationSemanticPolicy.acceptsScreenshotDelivery(target: 18, foreground: 0, kind: kind))
        }
    }
    @Test func missingRecipientCanOnlyContinueAnAlreadyOwnedNativeTabSession() {
        #expect(!DestinationSemanticPolicy.acceptsKeyDown(target: 0, foreground: 17, key: 8, nativeTabHeld: true))
        #expect(!DestinationSemanticPolicy.acceptsKeyDown(target: 0, foreground: 17, key: 48, nativeTabHeld: false))
        #expect(DestinationSemanticPolicy.acceptsKeyDown(target: 0, foreground: 17, key: 48, nativeTabHeld: true))
        #expect(DestinationSemanticPolicy.acceptsKeyDown(target: 18, foreground: 17, key: 48, nativeTabHeld: true))
        #expect(DestinationSemanticPolicy.acceptsKeyDown(target: 17, foreground: 17, key: 8, nativeTabHeld: false))
    }
    @Test func systemPanelUsesItsOwnRulesOverFinderTerminalOrRemoteWindows() {
        let panel = ApplicationContext(processID: 18, bundleID: "com.apple.screencaptureui", mode: .macOS)
        for mode: ApplicationMode in [.macOS, .terminal, .remoteWindows] {
            let foreground = ApplicationContext(processID: 17, bundleID: "underlying.app", mode: mode)
            let recipient = DestinationSemanticPolicy.context(target: 18, foreground: foreground, recipients: [18: panel])
            #expect(recipient == panel)
            #expect(DestinationSemanticPolicy.acceptsKeyDown(target: 18, foreground: 17, key: 8, nativeTabHeld: false))
            var processor = KeyboardEventProcessor()
            processor.configure(context: recipient!, enabled: true, layoutSupported: true, finderEnabled: true)
            processor.reconcileNeutralHardware()
            _ = processor.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
                modifierSide: .leftControl, modifierDown: true))
            for key: UInt16 in [8, 9, 7, 0, 6, 16, 1] {
                guard case .rewrite = processor.process(.init(.down, keyCode: key, modifiers: .control)) else {
                    Issue.record("A local panel must use native Windows equivalents, never foreground actions"); continue
                }
                _ = processor.process(.init(.up, keyCode: key, modifiers: .control))
            }
        }
    }
    @Test func unrecognizedOrMissingRecipientsCannotBorrowForegroundRules() {
        let foreground = ApplicationContext(processID: 17, bundleID: "com.apple.finder", mode: .macOS)
        #expect(DestinationSemanticPolicy.context(target: 17, foreground: foreground, recipients: [:]) == foreground)
        for target: Int32 in [0, -1] {
            #expect(DestinationSemanticPolicy.context(target: target, foreground: foreground, recipients: [:]) == nil)
        }
        #expect(DestinationSemanticPolicy.context(target: 18, foreground: foreground, recipients: [:])?.clipboardOnly == true)
        let remote = ApplicationContext(processID: 18, bundleID: "com.microsoft.rdc.macos", mode: .remoteWindows)
        #expect(DestinationSemanticPolicy.context(target: 18, foreground: foreground, recipients: [18: remote]) == remote)
    }
    @Test func firstControlCopyInASystemPanelWorksAfterANeutralProtectedApp() {
        var processor = KeyboardEventProcessor()
        processor.configure(context: .init(processID: 17, mode: .remoteWindows), enabled: true, layoutSupported: true)
        processor.reconcileNeutralHardware()
        // Annotated modifier delivery selects the panel before processing the
        // first Control edge. No key was held across the protected boundary.
        processor.configure(context: .init(processID: 18, bundleID: "com.apple.screencaptureui", mode: .macOS),
            enabled: true, layoutSupported: true, preservingModifiersOnAppChange: true)
        _ = processor.process(.init(.flagsChanged, keyCode: 59, modifiers: .control,
            modifierSide: .leftControl, modifierDown: true))
        #expect(processor.process(.init(.down, keyCode: 8, modifiers: .control)) ==
            .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
    }
    @Test func rawTransportSelectsRulesUsingReceivingAppInsteadOfSourceApp() {
        var target = KeyboardEventProcessor()
        target.configure(context: .init(processID: 17, bundleID: "com.apple.TextEdit", mode: .macOS), enabled: true, layoutSupported: true)
        target.reconcileNeutralHardware()
        _ = target.process(.init(.flagsChanged, keyCode: 59, modifiers: .control, modifierSide: .leftControl, modifierDown: true))
        #expect(target.process(.init(.down, keyCode: 6, modifiers: .control)) == .rewrite(keyCode: 6, modifiers: .command, ruleID: "windows.undo"))
        target.invalidate(); target.reconcileNeutralHardware()
        target.configure(context: .init(processID: 18, bundleID: "com.apple.Terminal", mode: .terminal), enabled: true, layoutSupported: true)
        _ = target.process(.init(.flagsChanged, keyCode: 59, modifiers: .control, modifierSide: .leftControl, modifierDown: true))
        #expect(target.process(.init(.down, keyCode: 6, modifiers: .control)) == .passThrough)
    }
}
