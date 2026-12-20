import Testing
import BridgeCore
@testable import BridgePlatform

struct EngineWakePolicyTests {
    @Test func counterOnlyChangesDoNotWakeTheHostOnEveryKeystroke() {
        var previous = EngineStatus(); previous.tapActive = true; previous.awaitingNeutral = false
        var next = previous; next.processed = 10; next.translated = 3; next.maxMicroseconds = 12
        #expect(!InputEngine.requiresHostWake(previous: previous, next: next, everyChange: false))
        // Only live diagnostics request every change. Remapping has a separate readiness signal.
        #expect(InputEngine.requiresHostWake(previous: previous, next: next, everyChange: true))
        #expect(!InputEngine.requiresHostWake(previous: previous, next: previous, everyChange: true))
    }
    @Test func everyMaterialStatusChangeStillWakesTheHost() {
        var previous = EngineStatus(); previous.tapActive = true; previous.awaitingNeutral = false
        previous.processed = 1
        let mutations: [(inout EngineStatus) -> Void] = [
            { $0.accessibility.toggle() }, { $0.listenAccess.toggle() }, { $0.postAccess.toggle() },
            { $0.secureInput.toggle() }, { $0.tapActive.toggle() }, { $0.awaitingNeutral.toggle() },
            { $0.fault = "fault" }, { $0.modifierWaitTimedOut.toggle() },
            { $0.emergencyPaused.toggle() }, { $0.manualPassThrough.toggle() },
            { $0.backendIssue = "issue" }, { $0.actionStatus = "action" },
            { $0.diagnostics = [DiagnosticRecord(id: 1, rule: "rule", application: "app", microseconds: 1)] }
        ]
        for mutation in mutations {
            var next = previous; next.processed = 2
            mutation(&next)
            #expect(InputEngine.requiresHostWake(previous: previous, next: next, everyChange: false))
        }
    }
    @Test func keyEdgesReadPermissionsAtMostOncePerIntervalButLifecycleAlwaysDoes() {
        let interval = InputEngine.keyEdgeAuthorizationInterval
        #expect(!InputEngine.authorizationCheckDue(requested: false, keyEdgeOnly: true, now: 10, last: 10 - interval / 2))
        #expect(InputEngine.authorizationCheckDue(requested: false, keyEdgeOnly: true, now: 10, last: 10 - interval))
        // Configuration changes, host maintenance and tap-disable events force a read.
        #expect(InputEngine.authorizationCheckDue(requested: true, keyEdgeOnly: true, now: 10, last: 10))
        #expect(InputEngine.authorizationCheckDue(requested: false, keyEdgeOnly: false, now: 10, last: 10))
        #expect(interval <= 1.0)
    }
    @Test func completedCalibrationReportsItselfSoTheHostIsWokenForIt() {
        let inbox = RemoteCalibrationInbox()
        #expect(!inbox.observe(processID: 7, key: 8, phase: .down, flags: .control, repeatKey: false))
        inbox.arm(identity: "source", processID: 7, session: 1)
        #expect(!inbox.observe(processID: 8, key: 8, phase: .down, flags: .control, repeatKey: false))
        #expect(!inbox.observe(processID: 7, key: 9, phase: .down, flags: .control, repeatKey: false))
        #expect(!inbox.observe(processID: 7, key: 8, phase: .down, flags: .control, repeatKey: true))
        #expect(inbox.observe(processID: 7, key: 8, phase: .down, flags: .control, repeatKey: false))
        #expect(inbox.take()?.semantics == .windows)
        #expect(!inbox.observe(processID: 7, key: 8, phase: .down, flags: .control, repeatKey: false))
    }

    @Test func discoveredHostStillNeedsItsFirstRealKeyboardObservation() {
        let host = RemoteProducer(processID: 7, identity: "vnc", session: 1, revision: 1,
                                  transport: .vnc, confidence: .known)
        let evidence = InputOriginEvidence(processID: 7, stateID: 0)
        let discovered = InputRoutingSnapshot(producers: [host])
        let observed = InputRoutingSnapshot(producers: [host], observedProducerPIDs: [7])
        let pointer = InputEngine.ProducerReport(observation: .init(processID: 7, isKeyboard: false), time: 10)
        for (snapshot, keyboard, expected) in [(discovered, true, true), (discovered, false, false), (observed, true, false)] {
            let origin = snapshot.classify(evidence, physicalBackend: .eventTap)
            #expect(InputEngine.shouldObserveProducer(evidence, origin: origin, routing: snapshot,
                isKeyboard: keyboard, recentlyReported: [pointer], now: 10) == expected)
        }
        #expect(InputEngine.shouldObserveProducer(evidence, origin: .unknown, routing: .init(),
            isKeyboard: true, recentlyReported: [pointer], now: 10))
        #expect(!InputEngine.shouldObserveProducer(evidence, origin: .unknown, routing: .init(),
            isKeyboard: false, recentlyReported: [pointer], now: 10))
        #expect(InputEngine.shouldObserveProducer(evidence, origin: .unknown, routing: .init(),
            isKeyboard: false, recentlyReported: [pointer], now: 13))
        let inbox = InputProducerInbox()
        #expect(inbox.observe(7, isKeyboard: false))
        #expect(inbox.observe(8, isKeyboard: false))
        #expect(inbox.observe(8, isKeyboard: true))
        #expect(inbox.observe(8, isKeyboard: false))
        #expect(inbox.takeObservations() == [.init(processID: 7, isKeyboard: false), .init(processID: 8, isKeyboard: true)])
    }
}
