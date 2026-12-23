import AppKit
import Testing
import BridgeCore
@testable import BridgePlatform

@MainActor struct RunningApplicationSnapshotTests {
    private final class Application: RunningApplicationInfo {
        var pid: Int32
        var isTerminated = false
        var launchDate: Date?
        var bundleIdentifier: String?
        var executableURL: URL? = URL(fileURLWithPath: "/Applications/Test.app/Contents/MacOS/Test")
        var name: String = "Test"
        var terminateWhileReadingMetadata = false
        var invalidateAfterPIDRead = false
        var pidReads = 0
        var metadataReads = 0

        init(_ pid: Int32, bundle: String = "com.apple.finder") {
            self.pid = pid; bundleIdentifier = bundle
        }
        var processIdentifier: Int32 {
            pidReads += 1
            let value = pid
            if invalidateAfterPIDRead { pid = -1 }
            return value
        }
        var localizedName: String? {
            metadataReads += 1
            if terminateWhileReadingMetadata { isTerminated = true }
            return name
        }
    }

    @Test func pidReuseEvenWithTheSameBundleInvalidatesTheOldIdentity() throws {
        let app = Application(7)
        app.launchDate = Date(timeIntervalSinceReferenceDate: 100)
        let old = try #require(RunningApplicationSnapshot.resolve(app, registry: nil, overrides: [:]))
        app.launchDate = Date(timeIntervalSinceReferenceDate: 200)
        let new = try #require(RunningApplicationSnapshot.resolve(app, registry: nil, overrides: [:]))
        #expect(new.replacesProcess(old) && !new.replacesProcess(new))
        #expect(old.launchTime == 100 && new.launchTime == 200)
    }

    @Test func incrementalSnapshotsRetainLiveProtectedAppsAndSweepMissedExits() {
        let protected = ApplicationContext(processID: 50_000, mode: .remoteWindows)
        var index = RecipientContextIndex([protected.processID: protected])
        var peak = 0
        for pid: Int32 in 1...10_000 {
            var lookups = 0
            index.update(pid, with: .init(processID: pid, mode: .macOS)) { old in
                lookups += 1
                return old == protected.processID ? protected : nil
            }
            #expect(lookups <= 2)
            peak = max(peak, index.entries.count)
        }
        #expect(peak <= 4 && index.entries[protected.processID] == protected)
        #expect(index.entries[10_000]?.processID == 10_000)
    }

    @Test(arguments: [false, true])
    func shortLivedHelpersAreRecheckedWithoutEvictingLongLivedRecipients(surviveFirstCheck: Bool) {
        let live = Dictionary(uniqueKeysWithValues: (Int32(1)...512).map {
            ($0, ApplicationContext(processID: $0, mode: .virtualMachine))
        })
        var index = RecipientContextIndex(live)
        var peak = 0, maxLookups = 0
        for pid: Int32 in 513...10_512 {
            var lookups = 0
            index.update(pid, with: .init(processID: pid, mode: .macOS)) { old in
                lookups += 1
                if let resident = live[old] { return resident }
                return surviveFirstCheck && old == pid - 1 ? .init(processID: old, mode: .macOS) : nil
            }
            peak = max(peak, index.entries.count)
            maxLookups = max(maxLookups, lookups)
        }
        let shortLived = surviveFirstCheck ? 2 : 1
        #expect(peak == live.count + shortLived && maxLookups <= shortLived + 1)
        #expect(live.allSatisfy { index.entries[$0.key] == $0.value })
        #expect(index.entries[10_512]?.processID == 10_512)
    }

    @Test func reportedDuplicateMinusOneEntriesDoNotCrashOrDiscardLiveRecipients() throws {
        let registry = try ApplicationRegistry()
        let result = RunningApplicationSnapshot.collect([
            Application(-1), Application(42), Application(-1), Application(73, bundle: "com.apple.Terminal")
        ], registry: registry, overrides: [:])
        #expect(Set(result.keys) == [42, 73])
        #expect(result[42]?.mode == .macOS && result[73]?.mode == .terminal)
        let recipient = DestinationSemanticPolicy.context(target: 73, foreground: .init(processID: 42), recipients: result)
        #expect(recipient?.bundleID == "com.apple.Terminal" && recipient?.mode == .terminal)
    }

    @Test func delayedExitsCannotAccumulateBehindLongLivedApplications() {
        let residents = Dictionary(uniqueKeysWithValues: (Int32(1)...512).map {
            ($0, ApplicationContext(processID: $0, mode: .virtualMachine))
        })
        var index = RecipientContextIndex(residents)
        var peak = 0, maximumChecks = 0
        for pid: Int32 in 513...10_512 {
            var checks = 0
            index.update(pid, with: .init(processID: pid, mode: .macOS)) { old in
                checks += 1
                if let live = residents[old] { return live }
                // The exit notification was lost after several dozen launches.
                return pid - old <= 32 ? .init(processID: old, mode: .macOS) : nil
            }
            peak = max(peak, index.entries.count)
            maximumChecks = max(maximumChecks, checks)
        }
        #expect(peak <= residents.count + 64)
        #expect(maximumChecks <= 3)
        #expect(residents.allSatisfy { index.entries[$0.key] == $0.value })
        #expect(index.entries[10_512]?.processID == 10_512)
    }

    @Test func unknownExitRechecksCurrentOccupantAndDrainsStaleEntriesWithoutNewLaunches() {
        var old = ApplicationContext(processID: 1, mode: .macOS)
        old.launchTime = 1
        var replacement = ApplicationContext(processID: 1, mode: .remoteWindows)
        replacement.launchTime = 2
        let vm = ApplicationContext(processID: 2, mode: .virtualMachine)
        var index = RecipientContextIndex([1: old, 2: vm])
        for pid: Int32 in 3...130 {
            index.update(pid, with: .init(processID: pid, mode: .macOS)) { other in
                if other == 1 { return old }
                if other == 2 { return vm }
                return .init(processID: other, mode: .macOS)
            }
        }
        let live = [Int32(1): replacement, Int32(2): vm]
        var changed = false
        for _ in 0..<128 {
            var checks = 0
            if index.reviewAfterUnknownExit(recheck: { pid in
                checks += 1
                return live[pid]
            }) { changed = true }
            #expect(checks <= 3)
        }
        #expect(changed && index.entries == live)
        #expect(!index.reviewAfterUnknownExit { live[$0] })
    }

    @Test func nonpositiveAndTerminatedProcessesAreSkippedBeforeReadingMetadata() {
        let applications = [Application(-1), Application(-1), Application(0), Application(-23), Application(42)]
        applications.last?.isTerminated = true
        let result = RunningApplicationSnapshot.collect(applications, registry: nil, overrides: [:])
        #expect(result.isEmpty)
        #expect(applications.allSatisfy { $0.metadataReads == 0 })
    }

    @Test func duplicateValidPIDKeepsLatestContextAndRules() throws {
        let old = Application(42), updated = Application(42, bundle: "com.apple.Terminal")
        updated.name = "Terminal"
        let result = RunningApplicationSnapshot.collect([old, updated], registry: try ApplicationRegistry(),
                                                       overrides: ["com.apple.Terminal": .disabled])
        #expect(result.count == 1 && result[42]?.displayName == "Terminal")
        #expect(result[42]?.bundleID == "com.apple.Terminal" && result[42]?.mode == .disabled)
    }

    @Test func terminationDuringMetadataReadDoesNotPublishADeadRecipient() {
        let application = Application(42)
        application.terminateWhileReadingMetadata = true
        #expect(RunningApplicationSnapshot.collect([application], registry: nil, overrides: [:]).isEmpty)
    }

    @Test func capturedPIDIsUsedForBothDictionaryKeyAndContext() {
        let application = Application(42)
        application.invalidateAfterPIDRead = true
        let result = RunningApplicationSnapshot.collect([application], registry: nil, overrides: [:])
        #expect(application.pidReads == 1)
        #expect(result[42]?.processID == 42 && result[-1] == nil)
    }

    @Test func successiveLifecycleSnapshotsRemoveStaleRecipients() {
        let application = Application(42)
        var result = RunningApplicationSnapshot.collect([application], registry: nil, overrides: [:])
        #expect(result[42] != nil)
        application.isTerminated = true
        result = RunningApplicationSnapshot.collect([application, Application(-1), Application(-1)], registry: nil, overrides: [:])
        #expect(result.isEmpty)
        #expect(RunningApplicationSnapshot.collect([Application](), registry: nil, overrides: [:]).isEmpty)
    }

    @Test func missingRegistryKeepsTranslationDisabled() {
        let result = RunningApplicationSnapshot.collect([Application(42)], registry: nil, overrides: [:])
        #expect(result[42]?.mode == .disabled && result[42]?.isBrowser == false)
    }

    @Test func realAppKitAdapterHandlesCurrentProcess() throws {
        let application = NSRunningApplication.current
        let pid = application.processIdentifier
        let result = RunningApplicationSnapshot.contexts(for: [application, application], registry: try ApplicationRegistry(), overrides: [:])
        // A command-line test process may itself be a PID-less AppKit entry.
        if pid <= 0 || application.isTerminated {
            #expect(result.isEmpty)
        } else {
            let context = try #require(result[pid])
            #expect(result.count == 1 && context.processID == pid)
            #expect(context.executablePath == application.executableURL?.path)
        }
    }
}
