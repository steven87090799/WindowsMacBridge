import Foundation
import CoreGraphics
import Testing
import BridgeCore
@testable import BridgePlatform

struct RemoteAdapterTests {
    @MainActor @Test func keyboardArrivingDuringDiscoveryIsNotLostOrAttributedToAnotherPID() {
        var pending: [InputProducerInbox.Observation] = [
            .init(processID: 42, isKeyboard: true), .init(processID: 43, isKeyboard: false),
            .init(processID: 44, isKeyboard: true)
        ]
        let requested: Set<Int32> = [45]
        #expect(RemoteSourceRegistry.takeKeyboardEvidence(for: 42, requested: requested, pending: &pending))
        #expect(!RemoteSourceRegistry.takeKeyboardEvidence(for: 43, requested: requested, pending: &pending))
        #expect(!RemoteSourceRegistry.takeKeyboardEvidence(for: 42, requested: requested, pending: &pending))
        #expect(RemoteSourceRegistry.takeKeyboardEvidence(for: 45, requested: requested, pending: &pending))
        #expect(pending == [.init(processID: 44, isKeyboard: true)])
        #expect(RemoteSourceRegistry.takeKeyboardEvidence(for: 44, requested: [44], pending: &pending))
        #expect(pending.isEmpty)
    }

    @MainActor @Test func incompleteHostGetsOneTargetedCheckAfterInputAndStillNeedsVerification() throws {
        let unknown = RemoteProcessIdentity(pid: 31, birth: 10, path: "/fixture/remoting_me2me_host",
                                            signingID: "", teamID: "", signatureValid: false)
        let initial = RemoteAdapterCatalog.classify(unknown)
        let producer = RemoteProducer(processID: 31, identity: "fixture", session: 10, revision: 1,
            transport: initial.transport, confidence: initial.confidence, independentFlags: initial.independentFlags)
        var entry = RemoteSourceRegistry.Entry(identity: unknown, adapter: initial, producer: producer)
        let beforeInput = entry.takeKeyboardRetry()
        #expect(!beforeInput)
        entry.observed = true
        let firstRetry = entry.takeKeyboardRetry()
        #expect(firstRetry)
        for _ in 0..<100 {
            let repeatedRetry = entry.takeKeyboardRetry()
            #expect(!repeatedRetry)
        }
        #expect(!entry.producer.allowsAutomaticWindowsRules && !entry.producer.hasVerifiedGoogleFlags)

        var spoofed = unknown
        spoofed.signatureValid = true
        spoofed.signingID = "com.google.chromeremotedesktop.me2me-host"
        spoofed.teamID = "OTHER"
        #expect(!RemoteAdapterCatalog.hasIncompleteHostIdentity(spoofed))
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: unknown, to: spoofed) == nil)
        var unrelated = unknown
        unrelated.path = "/fixture/not-a-host"
        #expect(!RemoteAdapterCatalog.hasIncompleteHostIdentity(unrelated))

        var verified = spoofed
        verified.teamID = "EQHXZ8M8AV"
        let upgraded = try #require(RemoteAdapterCatalog.verifiedUpgrade(from: unknown, to: verified))
        let host = RemoteProducer(processID: 31, identity: "fixture", session: 10, revision: 2,
            transport: upgraded.transport, confidence: upgraded.confidence, independentFlags: upgraded.independentFlags)
        var router = RemoteSourceRouter(), config = SourceTranslationConfiguration()
        config.enabled = true; config.layoutSupported = true
        config.context = .init(processID: 101, mode: .macOS)
        let evidence = InputOriginEvidence(processID: 31, stateID: 2)
        router.update(.init(producers: [producer]), configuration: config)
        #expect(router.process(.init(.down, keyCode: 8, modifiers: .control), evidence: evidence).decision == .passThrough)
        producer.work.invalidate()
        router.update(.init(producers: [host]), configuration: config)
        #expect(router.translatedCount == 0)
        #expect(router.process(.init(.down, keyCode: 9, modifiers: .control), evidence: evidence).decision ==
            .rewrite(keyCode: 9, modifiers: .command, ruleID: "windows.paste"))
        #expect(router.translatedCount == 1)
    }

    @MainActor @Test func explicitViewerHandoffRevokesOnlyTheMatchingHostAndRetainsItsSettings() throws {
        let current = RemoteProducer(processID: 42, identity: "host", session: 9, revision: 1,
            transport: .googleRemoteDesktop, confidence: .known, semantics: .automatic, independentFlags: true)
        let other = RemoteProducer(processID: 43, identity: "host", session: 10, revision: 1,
            transport: .googleRemoteDesktop, confidence: .known, independentFlags: true)
        let status = RemoteSourceStatus(identity: "host", displayName: "fixture", processID: 42, session: 9,
            transport: .googleRemoteDesktop, confidence: .known, semantics: .automatic, observedInput: true, learned: false)
        var router = RemoteSourceRouter(), config = SourceTranslationConfiguration()
        config.enabled = true; config.layoutSupported = true
        config.context = .init(processID: 101, mode: .macOS)
        router.update(.init(producers: [current, other]), configuration: config)
        let input = InputOriginEvidence(processID: 42, stateID: 2)
        let first = router.process(.init(.down, keyCode: 8, modifiers: .control), evidence: input)
        _ = router.process(.init(.up, keyCode: 8), evidence: input)
        #expect(first.validity?.isCurrent == true)
        #expect(RemoteSourceRegistry.replacingWork(of: other, for: status, revision: 2) == nil)
        let replacement = try #require(RemoteSourceRegistry.replacingWork(of: current, for: status, revision: 2))
        #expect(other.work.isCurrent && first.validity?.isCurrent == false)
        #expect(replacement.work.isCurrent && replacement.hasVerifiedGoogleFlags && replacement.semantics == .automatic)
        router.update(.init(producers: [replacement, other]), configuration: config)
        let next = router.process(.init(.down, keyCode: 8, modifiers: .control), evidence: input)
        #expect(next.decision == .rewrite(keyCode: 8, modifiers: .command, ruleID: "windows.copy"))
        #expect(first.validity != next.validity)
    }
    @Test func asyncSourceValidationChecksLiveBirthWithoutWaitingForRegistryTick() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let birth = try #require(RemoteProcessResolver.birth(pid))
        let origin = SourceWorkGate(), frame = SourceWorkGate()
        let current = SourceWorkToken(origin: origin, frame: frame, producerProcessID: pid, producerSession: birth)
        let stale = SourceWorkToken(origin: origin, frame: frame, producerProcessID: pid, producerSession: birth &+ 1)
        #expect(current.validForAsyncWork && !stale.validForAsyncWork)
        #expect(stale.isCurrent, "The cached gate alone must not authorize a stale process session")
        frame.invalidate()
        #expect(!current.validForAsyncWork)
    }
    @Test func googleRequiresHostIdentityAndSignatureNotForegroundBrowser() {
        let browser = RemoteProcessIdentity(pid: 10, birth: 1, path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                                           signingID: "com.google.Chrome", teamID: "EQHXZ8M8AV", signatureValid: true)
        #expect(RemoteAdapterCatalog.classify(browser).confidence == .unknown)
        var host = browser
        host.signingID = "com.google.chromeremotedesktop.me2me-host"
        let adapter = RemoteAdapterCatalog.classify(host)
        #expect(adapter.transport == .googleRemoteDesktop && adapter.confidence == .known && adapter.independentFlags)
        host.signatureValid = false
        #expect(RemoteAdapterCatalog.classify(host).confidence != .known)
        host.signatureValid = true; host.teamID = "other"
        #expect(RemoteAdapterCatalog.classify(host).confidence != .known)
    }
    @Test func rediscoveryOnlyPromotesTheSameNowVerifiedGoogleHost() throws {
        let previous = RemoteProcessIdentity(pid: 31, birth: 10, path: "/fixture/remoting_me2me_host",
                                             signingID: "", teamID: "", signatureValid: false)
        var verified = previous
        verified.signingID = "com.google.chromeremotedesktop.me2me-host"
        verified.teamID = "EQHXZ8M8AV"
        verified.signatureValid = true
        let adapter = try #require(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: verified))
        #expect(adapter.transport == .googleRemoteDesktop && adapter.independentFlags)
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: verified, to: verified) == nil)
        var other = verified; other.pid += 1
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: other) == nil)
        other = verified; other.birth += 1
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: other) == nil)
        other = verified; other.path = "/fixture/Chrome"
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: other) == nil)
        other = verified; other.signatureValid = false
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: other) == nil)
        other = verified; other.teamID = "OTHER"
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: other) == nil)
        other = verified; other.signingID = "com.google.Chrome"
        #expect(RemoteAdapterCatalog.verifiedUpgrade(from: previous, to: other) == nil)
    }

    @Test func appleScreenSharingHostIsDiscoveredWithoutTrustingClientKeySemantics() {
        let path = "/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
        let host = RemoteProcessIdentity(pid: 42, birth: 1, path: path,
                                         signingID: "com.apple.screensharing.agent", teamID: "", signatureValid: true)
        #expect(RemoteAdapterCatalog.discoveryCandidate(path))
        let adapter = RemoteAdapterCatalog.classify(host)
        #expect(adapter.transport == .vnc && adapter.confidence == .known && !adapter.independentFlags)
        var impostor = host; impostor.signatureValid = false
        #expect(RemoteAdapterCatalog.classify(impostor).transport == .generic)
        impostor = host; impostor.path = "/Applications/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
        #expect(RemoteAdapterCatalog.classify(impostor).transport == .generic)
    }
    @Test func remoteClientsAreCandidatesWithoutClaimingInjectionSemantics() {
        for (id, transport) in [("com.microsoft.rdc.macos", RemoteTransport.microsoftRemoteDesktop),
                                ("com.p5sys.jump.mac.viewer", .jumpDesktop), ("com.anydesk.AnyDesk", .anyDesk),
                                ("com.teamviewer.TeamViewer", .teamViewer), ("tv.parsec.www", .parsec),
                                ("com.carriez.RustDesk", .rustDesk), ("com.nomachine.nxdock", .noMachine),
                                ("com.realvnc.vncviewer", .vnc)] {
            let p = RemoteProcessIdentity(pid: 42, birth: 1, path: "/test", signingID: id, teamID: "", signatureValid: true)
            let a = RemoteAdapterCatalog.classify(p)
            #expect(a.transport == transport && a.confidence == .likely && !a.independentFlags)
        }
        #expect(RemoteTransport.allCases.count == 11)
    }
    @Test func actualCGEventExposesProducerMetadataWithoutPostingOrReadingUserInput() throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: true))
        #expect(event.type == .flagsChanged)
        #expect(event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier))
        let identity = try #require(RemoteProcessResolver.identity(ProcessInfo.processInfo.processIdentifier))
        #expect(identity.pid > 0 && identity.birth > 0 && !identity.path.isEmpty)
        #expect(RemoteProcessResolver.birth(identity.pid) == identity.birth)
    }
    @Test func learningIsArmedForOneSourceAndDoesNotStoreTyping() {
        let inbox = RemoteCalibrationInbox()
        inbox.arm(identity: "remoteA", processID: 42, session: 9)
        #expect(!inbox.observe(processID: 43, key: 8, phase: .down, flags: .control, repeatKey: false))
        #expect(inbox.take() == nil)
        inbox.observe(processID: 42, key: 0, phase: .down, flags: [], repeatKey: false)
        #expect(inbox.take() == nil)
        #expect(!inbox.observe(processID: 42, key: 8, phase: .down, flags: .command, repeatKey: true))
        #expect(inbox.observe(processID: 42, key: 8, phase: .down, flags: .command, repeatKey: false))
        let learned = inbox.take()
        #expect(learned?.identity == "remoteA" && learned?.semantics == .alreadyTranslated && learned?.session == 9)
        inbox.observe(processID: 42, key: 8, phase: .down, flags: .control, repeatKey: false)
        #expect(inbox.take() == nil)
        inbox.arm(identity: "remoteA", processID: 42, session: 10); inbox.cancel()
        inbox.observe(processID: 42, key: 8, phase: .down, flags: .control, repeatKey: false)
        #expect(inbox.take() == nil)
    }
}
