import Testing
import BridgeCore

struct HIDTranslationTests {
    @Test func onlyWindowsGuestsNeedNativePhysicalOwnership() {
        for mode: ApplicationMode in [.remoteWindows,.virtualMachine] {
            #expect(HIDCapturePolicy.requiresNativePassThrough(mode: mode, layoutSupported: true))
        }
        for mode: ApplicationMode in [.macOS,.terminal,.ide,.game,.disabled] {
            #expect(!HIDCapturePolicy.requiresNativePassThrough(mode: mode, layoutSupported: true))
            #expect(!HIDCapturePolicy.requiresNativePassThrough(mode: mode, layoutSupported: false))
        }
    }
    @Test func everyGeneralAndBrowserRuleProducesItsCompiledHIDOutput() {
        for (rules, browser) in [(WindowsCompatibilityRules.general, false), (WindowsCompatibilityRules.browserCommandAlt, true)] {
            for rule in rules {
                var e = engine(browser: browser)
                for (flag, usage): (Modifiers, UInt16) in [(.control,0xe0),(.command,0xe3),(.option,0xe2),(.shift,0xe1)] {
                    if rule.input.modifiers.contains(flag) { _ = e.observe(device: 1, page: 7, usage: usage, down: true) }
                }
                guard let input = HIDKeyMap.usage[Int(rule.input.keyCode)], let expected = HIDKeyMap.usage[Int(rule.output.keyCode)] else { Issue.record("Missing key map for \(rule.id)"); continue }
                _ = e.observe(device: 1, page: 7, usage: input, down: true)
                let out = output(&e)
                #expect(out.keyCount == 1); #expect(out.keys[0] == expected)
                var flags: UInt8 = 0
                if rule.output.modifiers.contains(.control) { flags |= 1 }
                if rule.output.modifiers.contains(.command) { flags |= 8 }
                if rule.output.modifiers.contains(.option) { flags |= 4 }
                if rule.output.modifiers.contains(.shift) { flags |= 2 }
                #expect(out.modifiers == flags); #expect(!out.fn)
            }
        }
    }
    private func engine(_ mode: ApplicationMode = .macOS, browser: Bool = false,
                        windowsKeyModifier: WindowsKeyModifier = .option,
                        builtIn: Bool = false, fnSwap: Bool = false) -> HIDTranslationEngine {
        var e = HIDTranslationEngine(); _ = e.register(1, builtIn: builtIn); _ = e.register(2)
        e.configure(context: .init(processID: 10, bundleID: "test", mode: mode, isBrowser: browser),
                    layoutSupported: true, finderEnabled: true,
                    windowsKeyModifier: windowsKeyModifier, macBookFnControlSwap: fnSwap)
        return e
    }
    private func output(_ e: inout HIDTranslationEngine) -> HIDOutput {
        var out = HIDOutput(); let ok = e.render(into: &out); #expect(ok); return out
    }
    @Test func externalControlCopyKeepsPlainControlUntilShortcut() {
        var e = engine()
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        #expect(output(&e).modifiers == 1)
        _ = e.observe(device: 1, page: 7, usage: 6, down: true)
        let down = output(&e); #expect(!down.fn); #expect(down.modifiers == 8); #expect(down.keys[0] == 6)
        _ = e.observe(device: 1, page: 7, usage: 6, down: false)
        #expect(output(&e).modifiers == 1) // Physical Ctrl outlives this shortcut.
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: false)
        #expect(output(&e).isEmpty)
    }
    @Test func macBookFnControlSwapAffectsOnlyTheBuiltInDevice() {
        var e = engine(windowsKeyModifier: .option, builtIn: true, fnSwap: true)
        _ = e.observe(device: 1, page: 0xff, usage: 3, down: true)
        #expect(output(&e).modifiers == 1) // Built-in Fn becomes left Control.
        _ = e.observe(device: 1, page: 7, usage: 6, down: true)
        #expect(output(&e).modifiers == 8) // Fn+C becomes macOS Command+C.
        _ = e.observe(device: 1, page: 7, usage: 6, down: false)
        _ = e.observe(device: 1, page: 0xff, usage: 3, down: false)
        #expect(output(&e).isEmpty)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        #expect(output(&e).fn) // Built-in left Control becomes Fn.
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: false)
        _ = e.observe(device: 2, page: 7, usage: 0xe0, down: true)
        let external = output(&e)
        #expect(external.modifiers == 1 && !external.fn)
    }
    @Test func manualPassThroughRestoresPhysicalFnAndControlInRawAndLegacyModes() {
        for raw in [false, true] {
            var e = engine(windowsKeyModifier: .option, builtIn: true, fnSwap: true)
            e.configure(context: .init(processID: 10, bundleID: "test", mode: .macOS),
                layoutSupported: true, finderEnabled: true, windowsKeyModifier: .option,
                macBookFnControlSwap: true, transportOnly: raw)
            _ = e.observe(device: 1, page: 7, usage: 0xe6, down: true)
            _ = e.observe(device: 1, page: 7, usage: 0x13, down: true)
            _ = e.observe(device: 1, page: 7, usage: 0x13, down: false)
            _ = e.observe(device: 1, page: 7, usage: 0xe6, down: false)
            #expect(e.manualPassThrough)
            _ = e.observe(device: 1, page: 0xff, usage: 3, down: true)
            let fn = output(&e); #expect(fn.fn && fn.modifiers == 0)
            _ = e.observe(device: 1, page: 0xff, usage: 3, down: false)
            _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
            let control = output(&e); #expect(!control.fn && control.modifiers == 1)
        }
    }
    @Test func releasingShortcutModifierCannotLeaveOrResurrectPlainKey() {
        var e = engine()
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        _ = e.observe(device: 1, page: 7, usage: 6, down: true)
        #expect(output(&e).modifiers == 8)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: false)
        #expect(output(&e).isEmpty)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        let held = output(&e)
        #expect(held.modifiers == 1 && held.keyCount == 0)
        _ = e.observe(device: 1, page: 7, usage: 6, down: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: false)
        #expect(output(&e).isEmpty)
    }
    @Test func shortcutModifierFromSecondKeyboardKeepsOriginalChordUntilLastRelease() {
        var e = engine()
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        _ = e.observe(device: 2, page: 7, usage: 0xe0, down: true)
        _ = e.observe(device: 1, page: 7, usage: 6, down: true)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: false)
        let held = output(&e)
        #expect(held.modifiers == 8 && held.keyCount == 1)
        _ = e.observe(device: 2, page: 7, usage: 0xe0, down: false)
        #expect(output(&e).isEmpty)
    }
    @Test func disconnectingModifierKeyboardCannotResurrectHeldShortcut() {
        var e = engine()
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        _ = e.observe(device: 2, page: 7, usage: 6, down: true)
        #expect(output(&e).modifiers == 8)
        e.disconnect(1)
        #expect(output(&e).isEmpty)
        let registered = e.register(1)
        #expect(registered)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        #expect(output(&e).keyCount == 0)
    }
    @Test(arguments: [UInt64(0x0ddc0ffeebadf00d), UInt64(0xabcdef01)])
    func interleavedTwoKeyboardTransitionsEventuallyReleaseEverything(initial: UInt64) {
        var e = engine()
        let usages: [UInt16] = [0xe0, 0xe1, 0xe2, 6, 25, 0x2b]
        var held = Array(repeating: Array(repeating: false, count: usages.count), count: 2)
        var seed = initial
        var visited = Set<Int>(), overlaps = Set<Int>()
        func random() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed >> 32
        }
        var report = HIDOutput()
        for step in 0..<100_000 {
            let choice = random() % 100
            if choice < 85 {
                let device = Int(random() % 2), key = Int(random() % UInt64(usages.count))
                visited.insert(device * usages.count + key)
                held[device][key].toggle()
                if held[0][key] && held[1][key] { overlaps.insert(key) }
                _ = e.observe(device: UInt64(device + 1), page: 7, usage: usages[key], down: held[device][key])
            } else if choice < 92 {
                let mode: ApplicationMode = random() & 1 == 0 ? .macOS : .remoteWindows
                e.configure(context: .init(processID: mode == .macOS ? 10 : 20, mode: mode),
                            layoutSupported: true, finderEnabled: false)
            } else if choice < 97 {
                let device = Int(random() % 2)
                e.disconnect(UInt64(device + 1))
                held[device] = Array(repeating: false, count: usages.count)
                let registered = e.register(UInt64(device + 1))
                #expect(registered)
            } else {
                e.restart()
            }
            let rendered = e.render(into: &report)
            #expect(rendered)
            if step % 251 == 0 {
                #expect(report.keyCount <= 32)
                let keys = Array(report.keys.prefix(report.keyCount))
                #expect(Set(keys).count == keys.count)
            }
        }
        #expect(visited.count == 12 && overlaps.count == 6)
        for device in 0..<2 {
            for key in usages.indices where held[device][key] {
                _ = e.observe(device: UInt64(device + 1), page: 7, usage: usages[key], down: false)
            }
        }
        let rendered = e.render(into: &report)
        #expect(rendered)
        #expect(report.isEmpty)
        #expect(!e.faulted)
    }
    @Test func nativeAppSwitcherUsesPhysicalAltForBothLayouts() {
        for selected in WindowsKeyModifier.allCases {
            var e = engine(windowsKeyModifier: selected)
            let altUsage: UInt16 = 0xe3
            _ = e.observe(device: 1, page: 7, usage: altUsage, down: true)
            for _ in 0..<4 {
                _ = e.observe(device: 1, page: 7, usage: 0x2b, down: true)
                #expect(output(&e).modifiers == 8)
                _ = e.observe(device: 1, page: 7, usage: 0x2b, down: false)
                #expect(output(&e).modifiers == 8)
            }
            _ = e.observe(device: 1, page: 7, usage: altUsage, down: false)
            #expect(output(&e).isEmpty)
        }
    }
    @Test func hidWinActionsAndAltF4FollowTheSelectedPhysicalModifier() {
        for selected in WindowsKeyModifier.allCases {
            var e = engine(windowsKeyModifier: selected)
            let winUsage: UInt16 = 0xe2
            let altUsage: UInt16 = 0xe3
            _ = e.observe(device: 1, page: 7, usage: winUsage, down: true)
            #expect(e.observe(device: 1, page: 7, usage: 8, down: true) == .system(.openFinder))
            _ = e.observe(device: 1, page: 7, usage: 8, down: false)
            _ = e.observe(device: 1, page: 7, usage: winUsage, down: false)
            e.configure(context: .init(processID: 10, bundleID: "test", mode: .macOS),
                        layoutSupported: true, finderEnabled: true, altF4Enabled: true,
                        windowsKeyModifier: selected)
            _ = e.observe(device: 1, page: 7, usage: altUsage, down: true)
            #expect(e.observe(device: 1, page: 7, usage: 0x3d, down: true) == .window(.close))
            _ = e.observe(device: 1, page: 7, usage: 0x3d, down: false)
            _ = e.observe(device: 1, page: 7, usage: altUsage, down: false)
            #expect(output(&e).isEmpty)
        }
    }
    @Test func hidOptionalTextAndFinderDeleteRespectTheirToggles() {
        var e = engine()
        e.configure(context: .init(processID: 10, bundleID: "test", mode: .macOS),
                    layoutSupported: true, finderEnabled: false, textNavigationEnabled: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        _ = e.observe(device: 1, page: 7, usage: 0x50, down: true) // Ctrl+Left
        #expect(e.lastRuleID == nil)
        #expect(output(&e).modifiers == 1)
        _ = e.observe(device: 1, page: 7, usage: 0x50, down: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: false)
        e.configure(context: .init(processID: 10, bundleID: "com.apple.finder", mode: .macOS),
                    layoutSupported: true, finderEnabled: true, finderPermanentDeleteEnabled: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe1, down: true)
        #expect(e.observe(device: 1, page: 7, usage: 0x4c, down: true) == nil) // Shift+Delete
        _ = e.observe(device: 1, page: 7, usage: 0x4c, down: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe1, down: false)
        e.configure(context: .init(processID: 10, bundleID: "com.apple.finder", mode: .macOS),
                    layoutSupported: true, finderEnabled: true, finderPermanentDeleteEnabled: true)
        _ = e.observe(device: 1, page: 7, usage: 0xe1, down: true)
        #expect(e.observe(device: 1, page: 7, usage: 0x4c, down: true) == .finder(.permanentDelete))
    }
    @Test func protectedProfilesPreserveCtrlFnAltAndBrightness() {
        for mode: ApplicationMode in [.remoteWindows,.virtualMachine,.game,.disabled] {
            var e = engine(mode)
            _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
            // Remote/VM/game/disabled remain outside local Windows translation.
            _ = e.observe(device: 1, page: 7, usage: 29, down: true)
            let out = output(&e); #expect(out.modifiers == 1); #expect(!out.fn); #expect(out.keys[0] == 29)
            _ = e.observe(device: 1, page: 0x0c, usage: 0x6f, down: true)
            #expect(output(&e).consumerCount == 1)
        }
    }
    @Test func transitionWhileHeldDoesNotMigrateIntoRemote() {
        var e = engine()
        _ = e.observe(device: 1, page: 7, usage: 0xe2, down: true)
        _ = e.observe(device: 1, page: 7, usage: 0x2b, down: true)
        e.configure(context: .init(processID: 20, mode: .remoteWindows), layoutSupported: true, finderEnabled: false)
        #expect(output(&e).isEmpty)
        _ = e.observe(device: 1, page: 7, usage: 4, down: true)
        #expect(output(&e).isEmpty)
        for usage: UInt16 in [4,0x2b,0xe2] { _ = e.observe(device: 1, page: 7, usage: usage, down: false) }
        _ = e.observe(device: 1, page: 7, usage: 0xe2, down: true)
        #expect(output(&e).modifiers == 4)
    }
    @Test func disconnectDoesNotReleaseOtherKeyboardOwners() {
        var e = engine()
        for device: UInt64 in [1,2] {
            _ = e.observe(device: device, page: 7, usage: 0xe2, down: true)
            _ = e.observe(device: device, page: 7, usage: 4, down: true)
        }
        e.disconnect(1)
        let out = output(&e); #expect(out.keyCount == 1); #expect(out.modifiers == 4)
        e.disconnect(2); #expect(output(&e).isEmpty)
    }
    @Test func brightnessAndManualToggleArePairedWithoutRecursion() {
        var e = engine()
        e.configure(context: .init(processID: 10, bundleID: "com.apple.finder", mode: .macOS),
                    layoutSupported: true, finderEnabled: true, finderBrightnessEnterEnabled: true)
        _ = e.observe(device: 1, page: 0x0c, usage: 0x6f, down: true)
        #expect(output(&e).keys[0] == 0x28)
        _ = e.observe(device: 1, page: 0x0c, usage: 0x6f, down: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe6, down: true)
        _ = e.observe(device: 1, page: 7, usage: 0x13, down: true)
        #expect(e.manualPassThrough); #expect(output(&e).isEmpty)
        _ = e.observe(device: 1, page: 7, usage: 0x13, down: false)
        _ = e.observe(device: 1, page: 7, usage: 0xe6, down: false)
        _ = e.observe(device: 1, page: 0x0c, usage: 0x6f, down: true)
        #expect(output(&e).consumerCount == 1)
    }
    @Test func finderActionIsOnceAndOutputDoesNotHoldModifiers() {
        var e = engine()
        e.configure(context: .init(processID: 10, bundleID: "com.apple.finder", mode: .macOS), layoutSupported: true, finderEnabled: true)
        _ = e.observe(device: 1, page: 7, usage: 0xe0, down: true)
        let first = e.observe(device: 1, page: 7, usage: 0x1b, down: true)
        #expect(first == .finder(.cut)); #expect(output(&e).isEmpty)
        let duplicate = e.observe(device: 1, page: 7, usage: 0x1b, down: true)
        #expect(duplicate == nil)
    }
    @Test func stressOneHundredTwentyThousandEvents() {
        var e = engine(browser: true); var out = HIDOutput()
        for i in 0..<30_000 {
            let usage: UInt16 = i % 2 == 0 ? 6 : 0x17
            _ = e.observe(device: 1, page: 7, usage: 0xe4, down: true)
            _ = e.observe(device: 1, page: 7, usage: usage, down: true)
            let ok = e.render(into: &out); #expect(ok); #expect(out.modifiers == 8)
            _ = e.observe(device: 1, page: 7, usage: usage, down: false)
            _ = e.observe(device: 1, page: 7, usage: 0xe4, down: false)
        }
        #expect(output(&e).isEmpty); #expect(e.processed == 120_000); #expect(!e.faulted)
    }
}
