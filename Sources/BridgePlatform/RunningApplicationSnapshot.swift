import AppKit
import BridgeCore

@MainActor protocol RunningApplicationInfo {
    var processIdentifier: Int32 { get }
    var isTerminated: Bool { get }
    var bundleIdentifier: String? { get }
    var executableURL: URL? { get }
    var localizedName: String? { get }
    var launchDate: Date? { get }
}

extension RunningApplicationInfo {
    var launchDate: Date? { nil }
}

extension NSRunningApplication: RunningApplicationInfo {}

/// Keep every live app, including protected apps. For each new PID, revisit
/// up to three existing entries to sweep missed exits. No idle polling.
@MainActor public struct RecipientContextIndex {
    public private(set) var entries: [Int32: ApplicationContext]
    private var review: [Int32] = []
    private var recentArrival: Int32?
    private var survivedOnce: Int32?
    public init(_ entries: [Int32: ApplicationContext] = [:]) { self.entries = entries }

    @discardableResult private mutating func refresh(_ pid: Int32,
                                                     using recheck: (Int32) -> ApplicationContext?) -> Bool {
        guard entries[pid] != nil else { return false }
        let live = recheck(pid)
        entries[pid] = live?.processID == pid ? live : nil
        return entries[pid] != nil
    }

    @discardableResult public mutating func update(_ pid: Int32, with value: ApplicationContext?,
                                                  recheck: (Int32) -> ApplicationContext?) -> Bool {
        guard pid > 0, value == nil || value?.processID == pid, value != entries[pid] else { return false }
        if entries[pid] == nil {
            // A helper may survive the next launch and exit immediately after.
            // Give it a second look without starving the rotating sweep. When
            // both looks find a live app, return the spare slot to older PIDs.
            let recent = recentArrival, prior = survivedOnce
            recentArrival = pid
            survivedOnce = nil
            let stayedLive = prior.map { refresh($0, using: recheck) } ?? false
            if !stayedLive, let recent, refresh(recent, using: recheck) {
                survivedOnce = recent
            }
            if review.isEmpty { review = Array(entries.keys) }
            for _ in 0..<(stayedLive ? 2 : 1) {
                guard let earlier = review.popLast() else { break }
                guard earlier != prior, earlier != recent else { continue }
                refresh(earlier, using: recheck)
            }
        }
        entries[pid] = value
        return true
    }
}

/// NSWorkspace entries can outlive their processes, and a missing PID is -1.
/// Build a fresh, nontrapping recipient map from valid application identities.
@MainActor public enum RunningApplicationSnapshot {
    public static func contexts(for applications: [NSRunningApplication], registry: ApplicationRegistry?,
                                overrides: [String: ApplicationMode]) -> [Int32: ApplicationContext] {
        collect(applications, registry: registry, overrides: overrides)
    }

    public static func context(for application: NSRunningApplication, registry: ApplicationRegistry?,
                               overrides: [String: ApplicationMode]) -> ApplicationContext? {
        resolve(application, registry: registry, overrides: overrides)
    }

    static func collect<Application: RunningApplicationInfo>(_ applications: [Application], registry: ApplicationRegistry?,
                                                            overrides: [String: ApplicationMode]) -> [Int32: ApplicationContext] {
        var result: [Int32: ApplicationContext] = [:]
        for application in applications {
            guard let context = resolve(application, registry: registry, overrides: overrides) else { continue }
            // Repeated valid entries update their context instead of trapping.
            result[context.processID] = context
        }
        return result
    }

    static func resolve<Application: RunningApplicationInfo>(_ application: Application, registry: ApplicationRegistry?,
                                                            overrides: [String: ApplicationMode]) -> ApplicationContext? {
        // Capture the PID once so the dictionary key and its value cannot diverge.
        let pid = application.processIdentifier
        guard pid > 0, !application.isTerminated else { return nil }
        let bundle = application.bundleIdentifier ?? ""
        let path = application.executableURL?.path ?? ""
        let name = application.localizedName ?? "Unknown"
        let birth = application.launchDate?.timeIntervalSinceReferenceDate
        guard !application.isTerminated else { return nil }
        var result = ApplicationContext(processID: pid, bundleID: bundle, displayName: name,
                                  mode: registry?.mode(for: bundle, executablePath: path, overrides: overrides) ?? .disabled,
                                  executablePath: path, isBrowser: registry?.isBrowser(bundle) ?? false)
        result.launchTime = birth?.isFinite == true ? birth : nil
        return result
    }
}
