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
    // This ring schedules a later check, not eviction. An app that remains
    // alive stays in entries even after its PID leaves the ring.
    private var arrivals = [Int32](repeating: 0, count: 64)
    private var nextArrival = 0
    public init(_ entries: [Int32: ApplicationContext] = [:]) { self.entries = entries }

    @discardableResult private mutating func refresh(_ pid: Int32,
                                                     using recheck: (Int32) -> ApplicationContext?) -> Bool {
        guard entries[pid] != nil else { return false }
        let candidate = recheck(pid)
        let live = candidate?.processID == pid ? candidate : nil
        // entries is also held by the input thread. Avoid a dictionary copy
        // when a lifecycle check just confirms the existing occupant.
        if live != entries[pid] { entries[pid] = live }
        return live != nil
    }

    /// An exit notification may have lost its PID. Revisit a few known
    /// recipients instead of deleting an unverified identity or polling.
    @discardableResult public mutating func reviewAfterUnknownExit(
        recheck: (Int32) -> ApplicationContext?
    ) -> Bool {
        sweep(limit: 3, skipping: 0, and: 0, recheck: recheck)
    }

    @discardableResult private mutating func sweep(limit: Int, skipping first: Int32,
        and second: Int32, recheck: (Int32) -> ApplicationContext?) -> Bool {
        if review.isEmpty { review = Array(entries.keys) }
        var changed = false
        for _ in 0..<limit {
            guard let pid = review.popLast() else { break }
            guard pid != first, pid != second else { continue }
            let previous = entries[pid]
            refresh(pid, using: recheck)
            if entries[pid] != previous { changed = true }
        }
        return changed
    }

    @discardableResult public mutating func update(_ pid: Int32, with value: ApplicationContext?,
                                                  recheck: (Int32) -> ApplicationContext?) -> Bool {
        guard pid > 0, value == nil || value?.processID == pid, value != entries[pid] else { return false }
        if entries[pid] == nil {
            // Revisit helpers that outlived their first two launch events
            // without waiting for a full sweep of long-lived applications.
            let due = arrivals[nextArrival]
            let recent = arrivals[(nextArrival + arrivals.count - 1) % arrivals.count]
            let prior = entries[due] != nil ? due :
                arrivals[(nextArrival + arrivals.count - 2) % arrivals.count]
            arrivals[nextArrival] = pid
            nextArrival = (nextArrival + 1) % arrivals.count
            let stayedLive = refresh(prior, using: recheck)
            if !stayedLive && recent != prior { refresh(recent, using: recheck) }
            sweep(limit: stayedLive ? 2 : 1, skipping: prior, and: recent, recheck: recheck)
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
