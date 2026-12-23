import Foundation
import Testing
import BridgeCore
import HIDProtocol
@testable import BridgePlatform

private final class OfflineHelper: NSObject, HIDHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var reply: (() -> Void)?
    private var configureCount = 0
    var configurations: Int { lock.lock(); defer { lock.unlock() }; return configureCount }
    var hasStop: Bool { lock.lock(); defer { lock.unlock() }; return reply != nil }
    func acknowledge() { lock.lock(); let action = reply; reply = nil; lock.unlock(); action?() }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: HIDHelperProtocol.self)
        connection.exportedObject = self; connection.resume(); return true
    }
    func configure(_ data: Data, withReply reply: @escaping (Data) -> Void) {
        lock.lock(); configureCount += 1; lock.unlock()
        reply((try? JSONEncoder().encode(HIDStatus())) ?? Data())
    }
    func stop(withReply reply: @escaping () -> Void) { lock.lock(); self.reply = reply; lock.unlock() }
    func requestInputAccess(withReply reply: @escaping (Bool) -> Void) { reply(false) }
    func checkInputAccess(withReply reply: @escaping (Bool) -> Void) { reply(false) }
}

@MainActor struct BackendOwnershipTests {
    @Test func unidentifiableForegroundCannotAcquireCapture() {
        var connections = 0
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { listener.invalidate() }
        let client = HIDBackendClient(connectionFactory: {
            connections += 1
            return NSXPCConnection(listenerEndpoint: listener.endpoint)
        })
        client.start()
        var config = EngineConfiguration(); config.enabled = true
        for bundle in ["", String(repeating: "x", count: 257)] {
            config.context = .init(processID: 123, bundleID: bundle, mode: .macOS)
            client.update(config, active: true)
        }
        #expect(connections == 0 && !client.hasOwnership && !client.hasFreshVerifiedStatus)
        client.stop()
    }
    @Test func statusBurstHasOnlyOneWakeAndKeepsEmergencyPause() throws {
        let inbox = HIDStatusInbox()
        var status = HIDStatus()
        status.permissions = true; status.driverReady = true
        let normal = try JSONEncoder().encode(status)
        #expect(!inbox.offer(Data(repeating: 0, count: 16385), generation: 3))
        #expect(inbox.offer(normal, generation: 3))
        status.emergencyPaused = true
        let paused = try JSONEncoder().encode(status)
        #expect(!inbox.offer(paused, generation: 3))
        for _ in 0..<128 { #expect(!inbox.offer(normal, generation: 3)) }
        let samples = inbox.take()
        #expect(samples.map(\.status.emergencyPaused) == [true, false])
        #expect(inbox.take().isEmpty && inbox.offer(normal, generation: 4))
        #expect(!inbox.offer(paused, generation: 3))
        #expect(inbox.take().map(\.generation) == [4])
    }
    @Test func coalescedProtectiveTransitionDoesNotDependOnClockResolution() throws {
        let inbox = HIDStatusInbox()
        var status = HIDStatus()
        status.permissions = true; status.driverReady = true
        let normal = try JSONEncoder().encode(status)
        status.emergencyPaused = true
        let paused = try JSONEncoder().encode(status)
        #expect(inbox.offer(paused, generation: 7, received: 123))
        #expect(!inbox.offer(normal, generation: 7, received: 123))
        #expect(inbox.take().map(\.status.emergencyPaused) == [true, false])
        #expect(inbox.offer(paused, generation: 7, received: 124))
        #expect(!inbox.offer(paused, generation: 7, received: 124))
        #expect(inbox.take().map(\.status.emergencyPaused) == [true])
        #expect(inbox.take().isEmpty)
    }
    @Test func permissionProbeTransportFailureReturnsUnknownWithoutCapturing() async {
        let client = HIDBackendClient(connectionFactory: {
            NSXPCConnection(machServiceName: "local.WindowsMacBridge.MissingFixture.\(UUID().uuidString)")
        })
        defer { client.stop() }
        let grant: Bool? = await withCheckedContinuation { continuation in
            client.checkInputAccess { continuation.resume(returning: $0) }
        }
        #expect(grant == nil)
        #expect(!client.hasOwnership && !client.releasePending)
    }
    @Test func permissionSetupWorksBeforeBackendActivationWithoutCapturingAKeyboard() async {
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { listener.invalidate() }
        let client = HIDBackendClient(connectionFactory: { NSXPCConnection(listenerEndpoint: listener.endpoint) })
        var grant: Bool?
        // The production deadline deliberately returns unknown under stalled
        // scheduling. A bounded recheck still has to obtain an explicit reply;
        // repeated transport failures cannot satisfy the assertion below.
        for _ in 0..<3 {
            grant = await withCheckedContinuation { continuation in
                client.checkInputAccess { continuation.resume(returning: $0) }
            }
            if grant != nil { break }
        }
        #expect(grant == false)
        #expect(helper.configurations == 0 && !client.hasOwnership && !client.releasePending)
    }
    @Test func pendingStopConnectionDoesNotRetainItsController() async throws {
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { helper.acknowledge(); listener.invalidate() }
        var client: HIDBackendClient? = HIDBackendClient(connectionFactory: {
            NSXPCConnection(listenerEndpoint: listener.endpoint)
        }, stopAcknowledgementTimeout: 0.01)
        weak var released = client
        var config = EngineConfiguration(); config.enabled = true; config.generation = 1
        config.context = .init(processID: .max, bundleID: "test", mode: .macOS)
        client?.start(); client?.update(config, active: true)
        // stop() is valid with configure IPC still in flight. Do not yield to
        // unrelated parallel tests before establishing the pending-stop state.
        client?.stop()
        for _ in 0..<100 where !helper.hasStop { try await Task.sleep(for: .milliseconds(2)) }
        #expect(helper.hasStop)
        client = nil
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(released == nil)
    }
    @Test func realIPCStopTimeoutInvalidatesTheLeaseAndLatchesUnconfirmedRelease() async throws {
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { listener.invalidate() }
        let client = HIDBackendClient(connectionFactory: { NSXPCConnection(listenerEndpoint: listener.endpoint) }, stopAcknowledgementTimeout: 0.2)
        var config = EngineConfiguration(); config.enabled = true; config.generation = 1
        config.context = .init(processID: .max, bundleID: "test", mode: .macOS)
        client.start(); client.update(config, active: true)
        // Ownership is established synchronously by update. Yielding first can
        // let a heavily loaded runner expire configure's production deadline,
        // leaving no connection to release and testing a different transition.
        #expect(client.hasOwnership)
        client.releaseOwnership()
        // Check the synchronous transition before yielding. CI can suspend the
        // MainActor past the deadline while the helper receives the stop IPC;
        // observing its receipt does not imply that the deadline is still open.
        #expect(client.releasePending)
        for _ in 0..<100 where !helper.hasStop { try await Task.sleep(for: .milliseconds(2)) }
        #expect(helper.hasStop)
        try await Task.sleep(for: .milliseconds(250))
        #expect(!client.releasePending && !client.hasOwnership)
        #expect(client.status.state.contains("未獲確認") && client.releaseUnconfirmed)
        // A late reply belongs to a retired stop and cannot prove release.
        helper.acknowledge()
        for _ in 0..<20 { await Task.yield() }
        #expect(!client.releasePending && !client.hasOwnership && client.releaseUnconfirmed)
        client.clearUnconfirmedRelease()
        #expect(!client.releaseUnconfirmed)
        client.stop()
    }
    @Test func leavingHIDKeepsTheRetiringLeaseUntilItsStopIsAcknowledged() async throws {
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { helper.acknowledge(); listener.invalidate() }
        let slot = HIDBackendSlot(factory: {
            HIDBackendClient(connectionFactory: { NSXPCConnection(listenerEndpoint: listener.endpoint) })
        })
        var changes = 0; slot.onOwnershipChange = { changes += 1 }
        slot.synchronize(wanted: true)
        var config = EngineConfiguration(); config.enabled = true; config.generation = 1
        config.context = .init(processID: .max, bundleID: "test", mode: .macOS)
        slot.active?.update(config, active: true)
        #expect(slot.active?.hasOwnership == true)
        // HID -> EventTap: the old client must survive and keep gating new owners.
        slot.synchronize(wanted: false)
        #expect(slot.active == nil && slot.releasePending && slot.retiringCount == 1)
        for _ in 0..<1000 where !helper.hasStop { try await Task.sleep(for: .milliseconds(10)) }
        #expect(helper.hasStop && slot.releasePending)
        helper.acknowledge()
        for _ in 0..<1000 where slot.retiringCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(slot.retiringCount == 0 && changes > 0)
        // A heavily loaded runner can pass the 1.5 s stop deadline before the reply
        // is delivered; that path must fail closed, never report a silent release.
        #expect(slot.releaseUnconfirmed ? slot.releasePending : !slot.releasePending)
        slot.stopAll()
    }
    @Test func unacknowledgedStopFailsClosedUntilExplicitRestart() async throws {
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { helper.acknowledge(); listener.invalidate() }
        let slot = HIDBackendSlot(factory: {
            HIDBackendClient(connectionFactory: { NSXPCConnection(listenerEndpoint: listener.endpoint) },
                             stopAcknowledgementTimeout: 0.05)
        })
        slot.synchronize(wanted: true)
        var config = EngineConfiguration(); config.enabled = true; config.generation = 1
        config.context = .init(processID: .max, bundleID: "test", mode: .macOS)
        slot.active?.update(config, active: true)
        slot.synchronize(wanted: false)
        #expect(slot.releasePending)
        // No acknowledgement: the deadline invalidates the lease and retires the
        // client, but the gate stays closed until the user restarts the engine.
        for _ in 0..<1000 where slot.retiringCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(slot.retiringCount == 0 && slot.releaseUnconfirmed && slot.releasePending)
        slot.clearUnconfirmedRelease()
        #expect(!slot.releasePending && !slot.releaseUnconfirmed)
        // A client that never connected has nothing to release.
        slot.synchronize(wanted: true); slot.synchronize(wanted: false)
        #expect(!slot.releasePending && slot.retiringCount == 0)
        slot.stopAll()
    }
    @Test func helperActionCannotUseCurrentOrOldEpochAsDestinationDeliveryEvidence() async throws {
        let helper = OfflineHelper()
        let listener = NSXPCListener.anonymous(); listener.delegate = helper; listener.resume()
        defer { helper.acknowledge(); listener.invalidate() }
        let client = HIDBackendClient(connectionFactory: { NSXPCConnection(listenerEndpoint: listener.endpoint) })
        var config = EngineConfiguration(); config.enabled = true; config.layoutSupported = true; config.generation = 10
        config.context = .init(processID: .max, bundleID: "test", mode: .macOS)
        var captures = 0; client.onScreenshot = { _ in captures += 1 }
        client.update(config, active: true)
        client.performAction("screenshot.region", processID: .max, generation: 1)
        for _ in 0..<10 { await Task.yield() }; #expect(captures == 0)
        config.deviceInputs = [.init(identity: "a", experience: .nativeMac)]
        client.update(config, active: true)
        client.performAction("screenshot.region", processID: .max, generation: 1)
        for _ in 0..<10 { await Task.yield() }; #expect(captures == 0)
        client.performAction("screenshot.region", processID: .max, generation: 2)
        for _ in 0..<10 { await Task.yield() }; #expect(captures == 0 && config.generation == 10)
        client.stop()
    }
}
