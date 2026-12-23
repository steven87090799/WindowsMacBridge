import Foundation
import Testing
import BridgeCore
@testable import BridgePlatform

@MainActor private final class KeyboardBackendFixture: MacBookKeyboardMappingBackend {
    var portable = true
    var bootID = "test-boot-1"
    var rows: [MacBookKeyboardService] = [MacBookKeyboardService(identity:
        MacBookKeyboardIdentity(registryID: 1, builtIn: true, vendorID: 1452, transport: "SPI",
                                product: "Apple Internal Keyboard / Trackpad"), userMapping: [])]
    var writes: [(UInt64, [NativeKeyMapping])] = []
    var acceptWrite = true, lieAboutWrite = false, acceptObservation = true
    var inventoryAvailable = true
    var inventoryReads = 0, observationAttempts = 0
    var keysNeutral = true
    var change: (@MainActor () -> Void)?
    var beforeInventory: ((Int) -> Void)?
    func services() -> [MacBookKeyboardService]? {
        inventoryReads += 1
        beforeInventory?(inventoryReads)
        return inventoryAvailable ? rows : nil
    }
    var removed = Set<UInt64>()
    func confirmedRemoved(serviceID: UInt64) -> Bool { removed.contains(serviceID) }
    var beforeWrite: (() -> Void)?
    func write(_ mapping: [NativeKeyMapping], replacing service: MacBookKeyboardService) -> MacBookMappingWrite {
        let serviceID = service.identity.registryID
        beforeWrite?()
        guard rows.first(where: { $0.identity.registryID == serviceID }) == service else { return .conflict }
        guard keysNeutral else { return .modifiersHeld }
        writes.append((serviceID, mapping))
        guard acceptWrite, let i = rows.firstIndex(where: { $0.identity.registryID == serviceID }) else { return .rejected }
        if !lieAboutWrite { rows[i].userMapping = mapping }
        return .submitted
    }
    func observeChanges(_ action: @escaping @MainActor () -> Void) -> Bool {
        observationAttempts += 1
        if acceptObservation { change = action }
        return acceptObservation
    }
    func stopObserving() { change = nil }
}

@MainActor struct MacBookKeyboardMapperTests {
    @Test func stickyPowerDoesNotPreventApplyRestoreOrResumeAfterUnlock() {
        let (name, defaults) = defaults(), backend = KeyboardBackendFixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        backend.keysNeutral = HardwareModifierGate.isNeutral(flags: []) { $0 == 127 || $0 == 57 || $0 == 8 }
        for cycle in 1...4 {
            mapper.configure(enabled: true, sessionActive: true)
            #expect(mapper.status.mappedDevices == 1 && !mapper.status.awaitingNeutral)
            #expect(backend.rows[0].userMapping == MacBookFnControlMapping.swap)
            mapper.configure(enabled: true, sessionActive: false)
            #expect(!mapper.status.restorePending && !mapper.status.awaitingNeutral)
            #expect(backend.rows[0].userMapping == [] && backend.writes.count == 2 * cycle)
        }
        mapper.stop()
    }

    @Test func finalModifierRaceRetriesBothDirectionsWithoutReadingInventoryWhileHeld() {
        let (name, defaults) = defaults(), backend = KeyboardBackendFixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        for enable in [true, false] {
            let before = backend.writes.count
            backend.beforeWrite = { [weak backend] in
                backend?.keysNeutral = false
                backend?.beforeWrite = nil
            }
            mapper.configure(enabled: enable)
            #expect(mapper.status.awaitingNeutral)
            #expect(mapper.status.restorePending == !enable)
            let reads = backend.inventoryReads
            for _ in 0..<100 { mapper.retryAfterModifierRelease() }
            #expect(backend.inventoryReads == reads && backend.writes.count == before)
            backend.keysNeutral = true
            mapper.retryAfterModifierRelease()
            #expect(!mapper.status.awaitingNeutral && !mapper.status.restorePending)
            #expect(backend.writes.count == before + 1)
            #expect(backend.rows[0].userMapping == (enable ? MacBookFnControlMapping.swap : []))
        }
        mapper.stop()
    }

    @Test func delayedReleaseNeverReappliesACancelledSwap() {
        let (name, defaults) = defaults(), backend = KeyboardBackendFixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        backend.keysNeutral = false
        mapper.configure(enabled: true)
        #expect(mapper.status.awaitingNeutral)
        mapper.configure(enabled: false)
        backend.keysNeutral = true
        mapper.retryAfterModifierRelease()
        #expect(!mapper.status.awaitingNeutral && backend.writes.isEmpty)
    }

    @Test(arguments: [0, 1, 2])
    func concurrentInputOrMappingChangePreventsStaleWrite(change: Int) {
        let (name, defaults) = defaults(), backend = KeyboardBackendFixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        backend.beforeInventory = { [weak backend] read in
            guard read == 2, let backend else { return }
            if change == 0 { backend.rows[0].userMapping = [.init(4, 5)] }
            if change == 1 { backend.rows[0].modifierMapping = [.init(4, 5)] }
            if change == 2 { backend.keysNeutral = false }
        }
        mapper.configure(enabled: true)
        #expect(backend.writes.isEmpty && mapper.status.issue != nil)
    }
    @Test func finalPreconditionConflictNeverRollsBackAnExternalSwap() {
        let (name, defaults) = defaults(), backend = KeyboardBackendFixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        backend.beforeWrite = { [weak backend] in
            backend?.rows[0].userMapping = MacBookFnControlMapping.swap
            backend?.beforeWrite = nil
        }
        mapper.configure(enabled: true)
        #expect(mapper.status.issue != nil && mapper.status.mappedDevices == 0)
        mapper.stop()
        #expect(backend.writes.isEmpty && backend.rows[0].userMapping == MacBookFnControlMapping.swap)
        #expect(PrivateMappingJournal.isMissing(url))
    }

    @Test func unknownBootAndCorruptFilePreserveAndRecoverFromTheVerifiedMirror() throws {
        let (name, defaults) = defaults(), backend = KeyboardBackendFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let url = root.appendingPathComponent("journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        let mirror = try #require(defaults.data(forKey: "macbook.fnControl.journal.v1"))
        let corrupt = Data("bad".utf8)
        #expect(PrivateMappingJournal.write(corrupt, to: url))
        let originalBoot = backend.bootID
        backend.bootID = ""
        let restarted = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        restarted.configure(enabled: false)
        #expect(restarted.status.restorePending && PrivateMappingJournal.load(url) == corrupt)
        #expect(defaults.data(forKey: "macbook.fnControl.journal.v1") == mirror)
        backend.bootID = originalBoot
        restarted.refresh()
        #expect(!restarted.status.restorePending && backend.rows[0].userMapping == [])
        #expect(PrivateMappingJournal.load(url.appendingPathExtension("unreadable")) == corrupt)
    }
    @Test func releasingNativeBackendWithoutStopReleasesItsNotificationContext() {
        for _ in 0..<20 {
            var backend: NativeMacBookKeyboardBackend? = NativeMacBookKeyboardBackend()
            weak var owner = backend
            #expect(backend?.observeChanges {} == true)
            weak var context = backend?.observationContext
            #expect(context != nil)
            backend = nil
            #expect(owner == nil && context == nil)
        }
    }

    @Test(arguments: [253, 254, 256])
    func finalMappingMustFitTheReadbackLimit(count: Int) {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        backend.rows[0].userMapping = (0..<count).map { NativeKeyMapping(UInt64($0), UInt64($0)) }
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        if count == 253 { #expect(backend.writes.first?.1.count == 256) }
        else {
            #expect(backend.writes.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func partialMappingFailureRemainsVisibleAlongsideSuccessfulServices() {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        var second = backend.rows[0]
        second.identity.registryID = 2
        second.userMapping = nil
        backend.rows.append(second)
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        #expect(mapper.status.mappedDevices == 1)
        #expect(mapper.status.issue != nil)
        #expect(mapper.status.summary.contains(mapper.status.issue ?? "missing issue"))
        mapper.stop()
    }

    @Test func normalQuitWaitsForKeyReleaseAndVerifiesRestoration() async {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        let other = NativeKeyMapping(0x700000039, 0x700000029)
        backend.rows[0].userMapping = [other]
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        backend.keysNeutral = false
        var waits = 0
        let restored = await mapper.restoreForTermination(maximumAttempts: 4) {
            waits += 1
            #expect(backend.writes.count == 1)
            #expect(FileManager.default.fileExists(atPath: url.path))
            if waits == 2 { backend.keysNeutral = true }
        }
        #expect(restored && waits == 2)
        #expect(backend.writes.count == 2 && backend.rows[0].userMapping == [other])
        #expect(!mapper.status.restorePending && backend.change == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(defaults.object(forKey: "macbook.fnControl.journal.v1") == nil)
    }

    @Test func quitTimeoutKeepsTheJournalAndCanBeRetriedAfterRelease() async {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        backend.keysNeutral = false
        var waits = 0
        let restored = await mapper.restoreForTermination(maximumAttempts: 3) { waits += 1 }
        #expect(!restored && waits == 2)
        #expect(mapper.status.restorePending && backend.writes.count == 1)
        #expect(backend.rows[0].userMapping == MacBookFnControlMapping.swap)
        #expect(FileManager.default.fileExists(atPath: url.path))
        backend.keysNeutral = true
        let retried = await mapper.restoreForTermination(maximumAttempts: 1) { waits += 1 }
        #expect(retried && waits == 2 && backend.rows[0].userMapping == [])
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func quitCannotSucceedWithoutReadbackAndRetainsRecovery() async {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        backend.lieAboutWrite = true
        let restored = await mapper.restoreForTermination(maximumAttempts: 2) {}
        #expect(!restored && mapper.status.restorePending)
        #expect(backend.rows[0].userMapping == MacBookFnControlMapping.swap)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func interruptedQuitWaitDoesNotDiscardPendingRestoration() async {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true); backend.keysNeutral = false
        let restored = await mapper.restoreForTermination(maximumAttempts: 3) { throw CancellationError() }
        #expect(!restored && mapper.status.restorePending && backend.writes.count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
        // Cancelling quit resumes the user's existing setting.
        mapper.configure(enabled: true)
        #expect(mapper.status.mappedDevices == 1 && backend.writes.count == 1)
        backend.keysNeutral = true
        #expect(await mapper.restoreForTermination(maximumAttempts: 1))
    }

    @Test func quitWithNoOwnedMappingDoesNotWaitOrReadKeyboardInventory() async {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture(); backend.keysNeutral = false
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        var waits = 0
        #expect(await mapper.restoreForTermination { waits += 1 })
        #expect(waits == 0 && backend.inventoryReads == 0 && backend.writes.isEmpty)
    }

    @Test func heldModifierDefersNativeSwapAndRestoreUntilNeutral() {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture(); backend.keysNeutral = false
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        #expect(backend.writes.isEmpty)
        backend.keysNeutral = true; mapper.refresh()
        #expect(mapper.status.mappedDevices == 1)
        backend.keysNeutral = false; mapper.configure(enabled: true, eventTapBackend: false)
        #expect(mapper.status.restorePending && backend.rows[0].userMapping == MacBookFnControlMapping.swap)
        backend.keysNeutral = true; mapper.refresh()
        #expect(!mapper.status.restorePending && backend.rows[0].userMapping == [])
    }
    private func defaults() -> (String, UserDefaults) {
        let name = "WindowsMacBridge.Tests.FnControl." + UUID().uuidString
        return (name, UserDefaults(suiteName: name)!)
    }
    @Test func propertyReadbackStillRequiresPhysicalValidationAndTurningOffRestoresOriginalOnly() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let other = NativeKeyMapping(0x700000039, 0x700000029)
        backend.rows[0].userMapping = [other]
        backend.rows.append(MacBookKeyboardService(identity: MacBookKeyboardIdentity(registryID: 2,
            builtIn: false, vendorID: 1133, transport: "USB", product: "External keyboard"), userMapping: []))
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        #expect(mapper.status.mappedDevices == 1 && mapper.status.issue == nil)
        #expect(mapper.status.physicalVerificationPending)
        #expect(mapper.status.summary.contains("實體按鍵尚待確認"))
        #expect(!mapper.status.summary.contains("已交換"))
        #expect(mapper.status.routingNotice == nil)
        #expect(backend.rows[0].userMapping == [other] + MacBookFnControlMapping.swap)
        #expect(backend.rows[1].userMapping == [])
        mapper.configure(enabled: false)
        #expect(backend.rows[0].userMapping == [other] && mapper.status.mappedDevices == 0)
        #expect(!mapper.status.physicalVerificationPending)
        #expect(defaults.object(forKey: "macbook.fnControl.journal.v1") == nil)
    }
    @Test func virtualKeyboardPresenceWarnsAboutRoutingWithoutClaimingCaptureOrChangingItsMapping() {
        let (name, defaults) = defaults()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: url) }
        let backend = KeyboardBackendFixture()
        let external = NativeKeyMapping(0x700000039, 0x700000029)
        backend.rows.append(MacBookKeyboardService(identity: MacBookKeyboardIdentity(registryID: 2,
            builtIn: false, vendorID: 1452, transport: "", product: "Karabiner DriverKit VirtualHIDKeyboard", virtual: true),
            userMapping: [external]))
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: url)
        mapper.configure(enabled: true)
        #expect(mapper.status.mappedDevices == 1 && mapper.status.physicalVerificationPending)
        #expect(mapper.status.routingNotice?.contains("這不代表它正在接管內建鍵盤") == true)
        #expect(backend.writes.map(\.0) == [1])
        #expect(backend.rows[1].userMapping == [external])
        // Virtual keyboards can disappear or be present while the physical device is ignored.
        backend.rows.removeLast(); mapper.refresh()
        #expect(mapper.status.routingNotice == nil && mapper.status.physicalVerificationPending)
        mapper.stop()
        #expect(!mapper.status.physicalVerificationPending && mapper.status.routingNotice == nil)
    }
    @Test func reportedFnUsageUsesTheFullUsagePageAndRejectsMalformedMetadata() {
        #expect(NativeMacBookKeyboardBackend.fnUsage(page: NSNumber(value: 0xff), usage: NSNumber(value: 3)) == MacBookFnControlMapping.fn)
        #expect(NativeMacBookKeyboardBackend.fnUsage(page: NSNumber(value: 0xff01), usage: NSNumber(value: 3)) == MacBookFnControlMapping.vendorFn)
        #expect(NativeMacBookKeyboardBackend.fnUsage(page: nil, usage: NSNumber(value: 3)) == nil)
        for value: NSNumber in [NSNumber(value: true), NSNumber(value: -1), NSNumber(value: 0x10000), NSNumber(value: 3.5)] {
            #expect(NativeMacBookKeyboardBackend.fnUsage(page: value, usage: NSNumber(value: 3)) == nil)
            #expect(NativeMacBookKeyboardBackend.fnUsage(page: NSNumber(value: 0xff), usage: value) == nil)
        }
    }
    @Test func universalControlAndExternalKeyboardsNeverGetChangedOnEitherMac() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        backend.rows[0].identity.product = "V-Apple Internal Keyboard / Trackpad"
        backend.rows.append(MacBookKeyboardService(identity: MacBookKeyboardIdentity(registryID: 2,
            builtIn: false, vendorID: 1452, transport: "USB", product: "Magic Keyboard"), userMapping: []))
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        #expect(backend.writes.isEmpty && mapper.status.mappedDevices == 0)
        backend.rows[0].identity.product = "Apple Internal Keyboard / Trackpad"
        backend.portable = false; mapper.refresh()
        #expect(backend.writes.isEmpty)
    }
    @Test func setterSuccessIsNotReportedAsWorkingWithoutReadback() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture(); backend.lieAboutWrite = true
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        #expect(mapper.status.mappedDevices == 0 && mapper.status.issue != nil)
        #expect(backend.rows[0].userMapping == [])
    }
    @Test func conflictsAndUnknownPropertyFormatsFailClosed() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        backend.rows[0].modifierMapping = [NativeKeyMapping(MacBookFnControlMapping.leftControl, 0x7000000e3)]
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        #expect(backend.writes.isEmpty && mapper.status.issue != nil)
        backend.rows[0].modifierMapping = []; backend.rows[0].userMapping = nil; mapper.refresh()
        #expect(backend.writes.isEmpty && mapper.status.issue != nil)
        backend.rows[0].userMapping = [NativeKeyMapping(MacBookFnControlMapping.fn, 0x7000000e3)]; mapper.refresh()
        #expect(backend.writes.isEmpty && mapper.status.issue != nil)
    }
    @Test func sessionAndHIDTransitionRestoreRatherThanSwapTwice() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let active = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        active.configure(enabled: true)
        active.configure(enabled: true, sessionActive: false)
        #expect(backend.rows[0].userMapping == [])
        active.configure(enabled: true)
        #expect(active.status.mappedDevices == 1)
        active.configure(enabled: true, eventTapBackend: false)
        #expect(backend.rows[0].userMapping == [] && active.status.mappedDevices == 0)
        active.stop()
    }
    @Test func crashJournalRecoversOnNextLaunchAndNewBootDoesNotReuseOldOwnership() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let previous = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        previous.configure(enabled: true)
        let restarted = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        restarted.configure(enabled: true)
        #expect(restarted.status.mappedDevices == 1 && backend.writes.count == 1)
        restarted.stop()
        #expect(backend.rows[0].userMapping == [])
        previous.configure(enabled: true)
        backend.bootID = "test-boot-2"
        // A reboot removed service properties. Preserve a new unrelated remapping with the same numeric ID.
        let newMapping = NativeKeyMapping(MacBookFnControlMapping.fn, 0x7000000e3)
        backend.rows[0].userMapping = [newMapping]
        let newBoot = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        newBoot.configure(enabled: false)
        #expect(backend.rows[0].userMapping == [newMapping])
    }
    @Test func deviceNotificationReappliesLostPropertyWithoutPolling() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let active = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        active.configure(enabled: true)
        backend.rows[0].userMapping = []; backend.change?()
        #expect(active.status.mappedDevices == 1 && backend.writes.count == 2)
        active.refresh()
        #expect(backend.writes.count == 2)
        active.stop()
    }
    @Test func externalEditDuringLeaseIsPreservedAndOwnedRemainderRemoved() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        let external = NativeKeyMapping(MacBookFnControlMapping.leftControl, 0x7000000e3)
        backend.rows[0].userMapping = MacBookFnControlMapping.swap.filter { $0.source != external.source } + [external]
        mapper.refresh()
        #expect(backend.rows[0].userMapping == [external] && mapper.status.mappedDevices == 0 && mapper.status.issue != nil)
        mapper.stop()
    }
    @Test func failedObservationAndFailedSetterNeverActivateMapping() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        backend.acceptObservation = false
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        #expect(backend.writes.isEmpty && mapper.status.mappedDevices == 0 && mapper.status.issue != nil)
        backend.acceptObservation = true; backend.acceptWrite = false
        mapper.configure(enabled: true)
        #expect(mapper.status.mappedDevices == 0 && mapper.status.issue != nil)
    }
    @Test func nativePropertyDecoderRejectsMalformedOrDuplicatePairs() {
        let source = "HIDKeyboardModifierMappingSrc", destination = "HIDKeyboardModifierMappingDst"
        let pair = [source: NSNumber(value: MacBookFnControlMapping.fn),
                    destination: NSNumber(value: MacBookFnControlMapping.leftControl)]
        #expect(NativeMacBookKeyboardBackend.decode(nil) == [])
        #expect(NativeMacBookKeyboardBackend.decode([pair]) == [MacBookFnControlMapping.swap[0]])
        #expect(NativeMacBookKeyboardBackend.decode([pair, pair]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode("not a map") == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: "bad", destination: NSNumber(value: 3)]]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: NSNumber(value: -1), destination: NSNumber(value: 3)]]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: NSNumber(value: true), destination: NSNumber(value: 3)]]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: NSNumber(value: 3), destination: NSNumber(value: false)]]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: NSNumber(value: 3.5), destination: NSNumber(value: 3)]]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: NSNumber(value: 3), destination: NSNumber(value: 4.5)]]) == nil)
        #expect(NativeMacBookKeyboardBackend.decode([[source: NSNumber(value: 3), destination: NSNumber(value: 4), "extra": 5]]) == nil)
    }
    @Test func unavailableInventoryKeepsRecoveryJournalUntilRestoreCanBeVerified() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        backend.inventoryAvailable = false; mapper.configure(enabled: false)
        #expect(mapper.status.issue != nil && mapper.status.restorePending && defaults.data(forKey: "macbook.fnControl.journal.v1") != nil)
        backend.inventoryAvailable = true; mapper.refresh()
        #expect(backend.rows[0].userMapping == [] && defaults.object(forKey: "macbook.fnControl.journal.v1") == nil)
    }
    @Test func failedRestoreBlocksHIDUntilOwnedMappingIsActuallyRemoved() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        backend.acceptWrite = false
        mapper.configure(enabled: true, eventTapBackend: false)
        #expect(mapper.status.restorePending && mapper.status.issue != nil && mapper.status.mappedDevices == 0)
        #expect(backend.rows[0].userMapping == MacBookFnControlMapping.swap)
        #expect(defaults.data(forKey: "macbook.fnControl.journal.v1") != nil)
        backend.acceptWrite = true; mapper.refresh()
        #expect(!mapper.status.restorePending && mapper.status.issue == nil && backend.rows[0].userMapping == [])
    }
    @Test func removedServiceOwnershipIsNotTransferredToReconnectedKeyboard() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let original = backend.rows[0]
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        backend.rows = []; backend.change?()
        #expect(mapper.status.restorePending && defaults.object(forKey: "macbook.fnControl.journal.v1") != nil)
        backend.removed.insert(1); backend.change?()
        #expect(mapper.status.mappedDevices == 0 && defaults.object(forKey: "macbook.fnControl.journal.v1") == nil)
        var reconnected = original; reconnected.identity.registryID = 3
        backend.rows = [reconnected]; backend.change?()
        #expect(mapper.status.mappedDevices == 1 && backend.writes.last?.0 == 3)
        mapper.stop()
        #expect(backend.rows[0].userMapping == [])
    }
    @Test func nativeServiceNotificationRegistrationRetainsBridgedKeys() {
        // Real property/notification API only. No keyboard is opened, seized, remapped,
        // or observed for input. Run in release mode too to cover ARC optimization.
        let native = NativeMacBookKeyboardBackend()
        for _ in 0..<4 {
            #expect(native.observeChanges {})
            native.stopObserving()
        }
        // An Apple Silicon MacBook on macOS 27 publishes 129 event services with
        // one keyboard; the old 128-service bound rejected the whole inventory.
        #expect(native.services() != nil)
        let report = native.diagnosticReport()
        #expect(report.contains("physical Fn/Control behavior and event routing are NOT verified"))
        for row in native.services() ?? [] {
            #expect(report.contains("service=0x" + String(row.identity.registryID, radix: 16)))
        }
        #expect(NativeMacBookKeyboardBackend.serviceScanLimit > 1024 &&
                NativeMacBookKeyboardBackend.keyboardServiceLimit <= NativeMacBookKeyboardBackend.serviceScanLimit)
    }
    @Test func disabledOrDesktopModeDoesNoInventoryOrObservationWork() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture()
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: false)
        mapper.refresh()
        #expect(backend.inventoryReads == 0 && backend.observationAttempts == 0)
        backend.portable = false
        mapper.configure(enabled: true)
        mapper.refresh()
        #expect(backend.inventoryReads == 0 && backend.observationAttempts == 0 && backend.writes.isEmpty)
        #expect(mapper.status.mappedDevices == 0 && mapper.status.issue == nil)
    }
    @Test func manualRecheckRetriesFailedNotificationsWithoutPolling() {
        let (name, defaults) = defaults(); defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal")) }
        let backend = KeyboardBackendFixture(); backend.acceptObservation = false
        let mapper = MacBookKeyboardMapper(backend: backend, defaults: defaults, journalURL: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".journal"))
        mapper.configure(enabled: true)
        #expect(backend.observationAttempts == 1 && backend.writes.isEmpty)
        backend.acceptObservation = true
        mapper.refresh()
        #expect(backend.observationAttempts == 2 && mapper.status.mappedDevices == 1)
        mapper.refresh()
        #expect(backend.observationAttempts == 2 && backend.writes.count == 1)
        mapper.stop()
    }
}
