import CoreGraphics
import Testing
import BridgeCore
@testable import BridgePlatform

struct ShortcutInputTraceTests {
    @Test func routeSummaryIncludesPolicyAndTransportWithoutPrivateIdentifiers() {
        let host = RemoteProducer(processID: 876, identity: "private-source", session: 5, revision: 6,
            transport: .googleRemoteDesktop, confidence: .known, semantics: .automatic, independentFlags: true)
        let routing = InputRoutingSnapshot(producers: [host])
        var app = ApplicationContext(processID: 789, bundleID: "private.bundle", displayName: "private label",
                                     mode: .macOS, executablePath: "/private/path")
        #expect(InputDiagnostics.shortcutRoute(origin: .remote(0), routing: routing, destination: app,
            policyCurrent: true) == "route=googleRemoteDesktop/known/automatic mode=macOS policy=current")
        app.mode = .remoteWindows
        app.clipboardOnly = true
        #expect(InputDiagnostics.shortcutRoute(origin: .physicalFallback, routing: routing, destination: app,
            policyCurrent: false) == "route=physicalFallback mode=remoteWindows/clipboardOnly policy=pending")
        for origin: InputSourceClass in [.unknown, .remote(-1), .remote(1)] {
            #expect(InputDiagnostics.shortcutRoute(origin: origin, routing: routing, destination: nil,
                policyCurrent: nil) == "route=unknown mode=unresolved policy=unchecked")
        }
    }

    @Test func traceAllowsOnlyClipboardChordsAndControlFnEdges() {
        for key: UInt16 in [0, 7, 8, 9] {
            for flags: Modifiers in [.control, .command, .fn] {
                #expect(InputEngine.tracesShortcutInput(type: .keyDown, key: key, flags: flags, isRepeat: false))
            }
            #expect(!InputEngine.tracesShortcutInput(type: .keyDown, key: key, flags: [], isRepeat: false))
            #expect(!InputEngine.tracesShortcutInput(type: .keyDown, key: key, flags: .shift, isRepeat: false))
            #expect(!InputEngine.tracesShortcutInput(type: .keyDown, key: key, flags: .control, isRepeat: true))
            #expect(!InputEngine.tracesShortcutInput(type: .keyUp, key: key, flags: .control, isRepeat: false))
        }
        for key in UInt16(0)..<128 {
            #expect(InputEngine.tracesShortcutInput(type: .flagsChanged, key: key, flags: [], isRepeat: false) == [59, 62, 63].contains(key))
            if ![0, 7, 8, 9].contains(key) {
                #expect(!InputEngine.tracesShortcutInput(type: .keyDown, key: key, flags: [.control, .fn], isRepeat: false))
            }
        }
    }
}
