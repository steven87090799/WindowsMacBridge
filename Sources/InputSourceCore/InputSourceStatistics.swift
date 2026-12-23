// Statistics fields adapted from vchewing-input-helper @ 43779320 (MIT).
// See Resources/Licenses/VChewingGuard.txt.
import Foundation
import CoreFoundation

public struct InputSourceStatistics: Equatable, Sendable {
    public var automaticCorrections = 0
    public var failedSelections = 0
    public var secureInputWaits = 0
    public var vChewingRestores = 0
    public var preservedExternalSelections = 0
    public var lastSuccessfulSelection: Date?
    public var recentVChewingRestores: [Date] = []
    public var previousStatisticsImported = false
    public init() {}
}

/// Low-frequency counters only; no keyboard data and at most 20 timestamps.
public final class InputSourceStatisticsStore {
    private let defaults: UserDefaults
    private let prefix = "inputSource.diagnostics."
    private let maximumRecentTimes = 20
    private let migrationKey = "inputSource.diagnostics.previousStatisticsMigrationCompleted"
    private let importedKey = "inputSource.diagnostics.previousStatisticsImported"
    private let contributionKey = "inputSource.diagnostics.previousStatistics.v2"

    public init(defaults: UserDefaults) { self.defaults = defaults }

    public var previousStatisticsMigrationCompleted: Bool {
        defaults.dictionary(forKey: contributionKey) != nil ||
            defaults.bool(forKey: migrationKey) || defaults.bool(forKey: importedKey)
    }

    public var snapshot: InputSourceStatistics {
        var result = InputSourceStatistics()
        let imported = defaults.dictionary(forKey: contributionKey)
        func total(_ name: String) -> Int { Self.add(count(name), Self.boundedCount(imported?[name])) }
        result.automaticCorrections = total("automaticCorrectionCount")
        result.failedSelections = total("failedSelectionCount")
        result.secureInputWaits = total("secureInputWaitCount")
        result.vChewingRestores = total("vChewingRestoreCount")
        result.preservedExternalSelections = count("preservedExternalSelectionCount")
        result.lastSuccessfulSelection = Self.validDate(defaults.object(forKey: prefix + "lastSuccessfulSelectionAt"))
        if let date = Self.validDate(imported?["lastSuccessfulSelectionAt"]) {
            result.lastSuccessfulSelection = max(result.lastSuccessfulSelection ?? date, date)
        }
        let oldTimes = Self.dates(imported?["recentVChewingRestoreTimes"], limit: maximumRecentTimes)
        result.recentVChewingRestores = oldTimes.isEmpty ? recentTimes :
            Array(Set(recentTimes + oldTimes).sorted().suffix(maximumRecentTimes))
        result.previousStatisticsImported = imported.map { !$0.isEmpty } ?? defaults.bool(forKey: importedKey)
        return result
    }

    /// Import only the six statistical fields, once. Existing bridge counters
    /// are added, dates are merged, and all settings/other legacy data are ignored.
    @discardableResult public func importPreviousStatistics(_ previous: [String: Any]?) -> Bool {
        guard !previousStatisticsMigrationCompleted else { return false }
        let previous = previous ?? [:]
        // Keep the contribution separate from live counters. Its presence (even
        // an empty dictionary) completes the import in the same defaults write.
        var imported: [String: Any] = [:]
        for name in ["automaticCorrectionCount", "failedSelectionCount", "secureInputWaitCount", "vChewingRestoreCount"] {
            let raw = previous["diagnostics." + name]
            guard Self.isValidCount(raw) else { continue }
            imported[name] = Self.boundedCount(raw)
        }
        if let oldDate = Self.validDate(previous["diagnostics.lastSuccessfulSelectionAt"]) {
            imported["lastSuccessfulSelectionAt"] = oldDate
        }
        let oldTimes = Self.dates(previous["diagnostics.recentVChewingRestoreTimes"], limit: maximumRecentTimes)
        if !oldTimes.isEmpty { imported["recentVChewingRestoreTimes"] = oldTimes }
        defaults.set(imported, forKey: contributionKey)
        // Older versions should skip importing again after a downgrade.
        defaults.set(true, forKey: migrationKey)
        return !imported.isEmpty
    }

    public func recordSelectionSuccess(automatic: Bool, restoredVChewing: Bool, at date: Date) {
        defaults.set(date, forKey: prefix + "lastSuccessfulSelectionAt")
        if automatic { increment("automaticCorrectionCount") }
        if restoredVChewing {
            increment("vChewingRestoreCount")
            defaults.set(Array((recentTimes + [date]).suffix(maximumRecentTimes)),
                         forKey: prefix + "recentVChewingRestoreTimes")
        }
    }

    public func recordFailedSelection() { increment("failedSelectionCount") }
    public func recordSecureInputWait() { increment("secureInputWaitCount") }
    public func recordPreservedExternalSelection() { increment("preservedExternalSelectionCount") }

    private var recentTimes: [Date] {
        Self.dates(defaults.object(forKey: prefix + "recentVChewingRestoreTimes"), limit: maximumRecentTimes)
    }
    private func count(_ name: String) -> Int { Self.boundedCount(defaults.object(forKey: prefix + name)) }
    private func increment(_ name: String) { defaults.set(Self.add(count(name), 1), forKey: prefix + name) }
    private static func add(_ lhs: Int, _ rhs: Int) -> Int { lhs > Int.max - rhs ? Int.max : lhs + rhs }
    private static func isValidCount(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue.isFinite && number.doubleValue >= 0
    }
    private static func boundedCount(_ value: Any?) -> Int {
        guard isValidCount(value), let number = value as? NSNumber else { return 0 }
        return number.doubleValue >= Double(Int.max) ? Int.max : Int(number.doubleValue)
    }
    private static func validDate(_ value: Any?) -> Date? {
        guard let date = value as? Date, date.timeIntervalSince1970.isFinite else { return nil }
        return date
    }
    private static func dates(_ value: Any?, limit: Int) -> [Date] {
        (value as? [Any] ?? []).suffix(limit).compactMap(validDate)
    }
}
