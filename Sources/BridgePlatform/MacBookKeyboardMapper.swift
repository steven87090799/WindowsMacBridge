import Foundation
import BridgeCore

public struct MacBookKeyboardService: Sendable, Equatable {
    public var identity: MacBookKeyboardIdentity
    /// nil means malformed/unsupported, rather than an empty mapping.
    public var userMapping: [NativeKeyMapping]?
    public var modifierMapping: [NativeKeyMapping]?
    public init(identity: MacBookKeyboardIdentity, userMapping: [NativeKeyMapping]?,
                modifierMapping: [NativeKeyMapping]? = []) {
        self.identity = identity; self.userMapping = userMapping; self.modifierMapping = modifierMapping
    }
}

/// A precondition conflict has not called the property setter. Never undo
/// a competing writer's mapping in that case, even if it matches our swap.
public enum MacBookMappingWrite: Sendable { case conflict, modifiersHeld, submitted, rejected }

@MainActor public protocol MacBookKeyboardMappingBackend: AnyObject {
    var portable: Bool { get }
    var bootID: String { get }
    /// All momentary modifiers are up. Unrelated key state is not a write barrier.
    var keysNeutral: Bool { get }
    func services() -> [MacBookKeyboardService]?
    func write(_ mapping: [NativeKeyMapping], replacing service: MacBookKeyboardService) -> MacBookMappingWrite
    func confirmedRemoved(serviceID: UInt64) -> Bool
    func observeChanges(_ action: @escaping @MainActor () -> Void) -> Bool
    func stopObserving()
}

public struct MacBookKeyboardMappingStatus: Equatable, Sendable {
    /// Services whose mapping properties match. This does not prove that input traverses them.
    public var mappedDevices = 0
    public var physicalVerificationPending = false
    public var routingNotice: String?
    public var summary = "已關閉"
    public var issue: String?
    public var restorePending = false
    public var awaitingNeutral = false
    public init() {}
}

/// Native service properties, outside Event Tap callbacks. No key capture or idle timer.
@MainActor public final class MacBookKeyboardMapper {
    private struct Journal: Codable, Equatable {
        var bootID: String
        var originals: [String: [NativeKeyMapping]] = [:]
    }
    private let backend: any MacBookKeyboardMappingBackend
    private let defaults: UserDefaults
    private let journalKey = "macbook.fnControl.journal.v1"
    private let journalURL: URL
    private var journal: Journal
    private var persistedJournal: Journal?
    private var recoveryBlocked = false
    private var damagedPrimary: Data?
    private var enabled = false
    private var permitted = true
    private var observing = false
    public private(set) var status = MacBookKeyboardMappingStatus()
    public var onChange: ((MacBookKeyboardMappingStatus) -> Void)?
    public var onDiagnostic: ((String) -> Void)?

    public init(backend: (any MacBookKeyboardMappingBackend)? = nil, defaults: UserDefaults = .standard,
                journalURL: URL? = nil) {
        let backend = backend ?? NativeMacBookKeyboardBackend()
        self.backend = backend; self.defaults = defaults
        self.journalURL = journalURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WindowsMacBridge/fn-control-journal.json")
        journal = Journal(bootID: backend.bootID)
        loadJournal()
    }

    private func loadJournal() {
        func decode(_ bytes: Data?) -> Journal? {
            guard let bytes, bytes.count <= 64 * 1024,
                  let item = try? JSONDecoder().decode(Journal.self, from: bytes),
                  !item.bootID.isEmpty, item.bootID.utf8.count <= 128, item.originals.count <= 128,
                  item.originals.allSatisfy({ key, pairs in
                      guard let id = UInt64(key), id > 0, String(id) == key else { return false }
                      return MacBookFnControlMapping.valid(pairs) && pairs.allSatisfy {
                          MacBookFnControlMapping.owns($0.source) && $0.source == $0.destination
                      }
                  }) else { return nil }
            return item
        }
        let boot = backend.bootID
        let primary = PrivateMappingJournal.load(journalURL)
        let mirror = defaults.object(forKey: journalKey)
        let missing = PrivateMappingJournal.isMissing(journalURL)
        recoveryBlocked = false; damagedPrimary = nil
        if missing && mirror == nil { journal = Journal(bootID: boot); return }
        guard !boot.isEmpty, primary != nil || missing else { recoveryBlocked = true; return }
        if let stored = decode(primary) {
            journal = stored.bootID == boot ? stored : Journal(bootID: boot)
        } else if let stored = decode(mirror as? Data), stored.bootID == boot {
            journal = stored
            damagedPrimary = primary
        } else if missing, let stored = decode(mirror as? Data), stored.bootID != boot {
            journal = Journal(bootID: boot)
        } else { recoveryBlocked = true }
    }

    /// The advanced HID backend already swaps Fn/Control, so it must not run this native swap too.
    public func configure(enabled: Bool, eventTapBackend: Bool = true, sessionActive: Bool = true) {
        self.enabled = enabled
        permitted = eventTapBackend && sessionActive
        refresh()
    }

    private func updateObservation() {
        let needed = enabled && permitted && backend.portable
        if needed && !observing {
            observing = backend.observeChanges { [weak self] in self?.refresh() }
        } else if !needed && observing {
            backend.stopObserving(); observing = false
        }
    }

    /// Recheck without enumerating HID services on unrelated input. A successful
    /// probe is only a hint. The final native write checks the modifiers again.
    public func retryAfterModifierRelease() {
        guard status.awaitingNeutral, backend.keysNeutral else { return }
        refresh()
    }

    public func refresh() {
        // Manual/lifecycle rechecks retry a failed registration. No timer is
        // needed, and desktop Macs never register an unused keyboard observer.
        updateObservation()
        let old = status
        var next = MacBookKeyboardMappingStatus()
        let shouldApply = enabled && permitted
        if recoveryBlocked || journal.bootID.isEmpty { loadJournal() }
        guard !recoveryBlocked, journal.originals.isEmpty || (!backend.bootID.isEmpty && journal.bootID == backend.bootID) else {
            next.issue = "無法核對開機身分或還原紀錄。已保留原件並暫停鍵盤交接，請重新檢查。"
            next.summary = next.issue!; next.restorePending = true
            publish(next, previous: old)
            return
        }
        if (!enabled || !backend.portable) && journal.originals.isEmpty {
            next.summary = enabled ? "等待本機 MacBook 內建鍵盤；外接／通用控制鍵盤保持原樣"
                : "已關閉；已還原本程式的交換"
            _ = saveJournal()
            publish(next, previous: old)
            return
        }
        guard let services = backend.services() else {
            next.issue = "無法讀取鍵盤服務；還原紀錄已保留，請重新檢查。"
            next.restorePending = !shouldApply && !journal.originals.isEmpty
            next.summary = next.issue!
            publish(next, previous: old)
            return
        }
        // An incomplete HID inventory is not a removal notification.
        let liveIDs = Set(services.map { String($0.identity.registryID) })
        for key in Array(journal.originals.keys) where !liveIDs.contains(key) {
            if let id = UInt64(key), backend.confirmedRemoved(serviceID: id) {
                journal.originals.removeValue(forKey: key)
            } else {
                next.issue = "暫時無法核對原鍵盤服務，已保留還原紀錄。"
                next.restorePending = true
            }
        }
        for service in services where service.identity.isLocalMacBookKeyboard(portable: backend.portable) {
            let id = service.identity.registryID, key = String(id)
            guard let current = service.userMapping, let modifiers = service.modifierMapping else {
                next.issue = "鍵盤映射格式無法確認；已保留原設定。"; continue
            }
            if !shouldApply {
                restore(service: service, current: current, next: &next)
                continue
            }
            guard !backend.bootID.isEmpty && observing else {
                restore(service: service, current: current, next: &next)
                next.issue = "無法建立鍵盤通知或開機身分；未套用交換。"; continue
            }
            if MacBookFnControlMapping.hasModifierConflict(modifiers) {
                restore(service: service, current: current, next: &next)
                next.issue = "系統修飾鍵已有 Fn／Ctrl 映射；請先還原該鍵盤，避免重複交換。"; continue
            }
            if journal.originals[key] != nil && MacBookFnControlMapping.containsSwap(current) {
                next.mappedDevices += 1; continue
            }
            if MacBookFnControlMapping.hasUserConflict(current) {
                restore(service: service, current: current, next: &next)
                next.issue = "其他映射正在使用 Fn／Ctrl；已停止交換並保留外部修改。"; continue
            }
            guard backend.keysNeutral else {
                next.awaitingNeutral = true
                next.issue = "請放開 Fn、Ctrl、Shift、Option 和 Command 後套用交換。"; continue
            }
            let desired = MacBookFnControlMapping.applying(to: current)
            guard MacBookFnControlMapping.valid(current), MacBookFnControlMapping.valid(desired) else {
                next.issue = "映射超過上限或格式不符，未修改鍵盤。"; continue
            }
            let original = current.filter { MacBookFnControlMapping.owns($0.source) }
            // Save ownership before mutation so a crash can be recovered on the next launch.
            let previous = journal.originals.updateValue(original, forKey: key)
            guard saveJournal() else {
                journal.originals[key] = previous
                next.issue = "無法保存還原紀錄；未修改鍵盤。"; continue
            }
            guard unchanged(service) else {
                journal.originals[key] = previous
                next.issue = "寫入前鍵盤或映射已變更，已保留目前設定。"; continue
            }
            let result = backend.keysNeutral ? backend.write(desired, replacing: service) : .modifiersHeld
            if result == .conflict || result == .modifiersHeld {
                journal.originals[key] = previous
                if result == .modifiersHeld {
                    next.awaitingNeutral = true
                    next.issue = "寫入前偵測到修飾鍵按下，放開後將重新檢查。"
                } else { next.issue = "寫入前偵測到其他鍵盤設定變更，已取消交換。" }
                continue
            }
            if result == .submitted, verified(id: id, mapping: desired) {
                next.mappedDevices += 1
            } else {
                // A successful property setter alone is not proof the system accepted it.
                if let actual = backend.services()?.first(where: { $0.identity == service.identity }),
                   let userMapping = actual.userMapping, actual.modifierMapping != nil {
                    restore(service: actual, current: userMapping, next: &next)
                }
                next.issue = "macOS 未接受或無法驗證 Fn／Ctrl 交換；請檢查授權並重新檢查。"
            }
        }
        if !saveJournal() {
            next.issue = "無法同步還原紀錄，請重新檢查。"; next.restorePending = true
        }
        next.restorePending = next.restorePending || (!shouldApply && !journal.originals.isEmpty)
        if next.mappedDevices > 0 {
            // A seized physical device may be re-emitted by a virtual keyboard.
            // Readback on the physical service says nothing about that event route.
            next.physicalVerificationPending = true
            next.summary = "已寫入 Fn ↔ 左 Ctrl 映射（\(next.mappedDevices) 個內建鍵盤）；實體按鍵尚待確認"
            if services.contains(where: { $0.identity.product.localizedCaseInsensitiveContains("karabiner") }) {
                next.routingNotice = "偵測到 Karabiner 虛擬鍵盤；這不代表它正在接管內建鍵盤。若 Fn+C 仍開啟控制中心，請在 Karabiner 的 Devices 對內建鍵盤關閉 Modify events，再以實體 Fn+C 測試。"
            }
        }
        else if !enabled { next.summary = next.issue == nil ? "已關閉；已還原本程式的交換" : "還原待處理" }
        else if !permitted { next.summary = "暫停原生交換（HID 後端或 Session 暫停）" }
        else if let issue = next.issue { next.summary = issue }
        else { next.summary = "等待本機 MacBook 內建鍵盤；外接／通用控制鍵盤保持原樣" }
        if let issue = next.issue, !next.summary.contains(issue) {
            next.summary += "；" + issue
        }
        publish(next, previous: old)
    }

    private func publish(_ next: MacBookKeyboardMappingStatus, previous: MacBookKeyboardMappingStatus) {
        status = next
        if previous != next {
            onChange?(next)
            onDiagnostic?([next.summary, next.routingNotice].compactMap { $0 }.joined(separator: "\n"))
        }
    }

    public func stop() {
        enabled = false
        backend.stopObserving(); observing = false
        refresh()
    }
    /// Normal quit must verify restoration before the process and its key-edge
    /// notifications disappear. Only this bounded shutdown window checks for
    /// released keys; a failure retains ownership and the recovery journal.
    public func restoreForTermination(maximumAttempts: Int = 61,
        waitForRelease: @MainActor () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(50))
        }) async -> Bool {
        guard maximumAttempts > 0, !Task.isCancelled else { return false }
        enabled = false
        for attempt in 0..<maximumAttempts {
            guard !Task.isCancelled else { return false }
            refresh()
            if !status.restorePending { return true }
            if attempt + 1 < maximumAttempts {
                do { try await waitForRelease() }
                catch { return false }
            }
        }
        return false
    }
    /// Property verification only. Never promote this to physical key verification.
    private func verified(id: UInt64, mapping: [NativeKeyMapping]) -> Bool {
        guard let actual = backend.services()?.first(where: { $0.identity.registryID == id })?.userMapping else { return false }
        return Set(actual.map { "\($0.source):\($0.destination)" }) == Set(mapping.map { "\($0.source):\($0.destination)" })
    }
    private func unchanged(_ service: MacBookKeyboardService) -> Bool {
        guard let rows = backend.services(), journal.bootID == backend.bootID,
              let row = rows.first(where: { $0.identity.registryID == service.identity.registryID }) else { return false }
        return row == service && row.identity.isLocalMacBookKeyboard(portable: backend.portable)
    }
    private func restore(service: MacBookKeyboardService, current: [NativeKeyMapping], next: inout MacBookKeyboardMappingStatus) {
        let serviceID = service.identity.registryID
        let key = String(serviceID)
        guard let original = journal.originals[key] else { return }
        let restored = MacBookFnControlMapping.restoring(current, original: original)
        guard restored == current || backend.keysNeutral else {
            next.awaitingNeutral = true
            next.issue = "請放開 Fn、Ctrl、Shift、Option 和 Command 後還原交換。"; return
        }
        guard unchanged(service) else { next.issue = "還原前映射已改變，等待重新確認。"; return }
        if restored == current { journal.originals.removeValue(forKey: key); return }
        guard MacBookFnControlMapping.valid(restored) else {
            next.issue = "還原映射格式無法確認，已保留還原紀錄。"; return
        }
        let result = backend.keysNeutral ? backend.write(restored, replacing: service) : .modifiersHeld
        if result == .submitted && verified(id: serviceID, mapping: restored) {
            journal.originals.removeValue(forKey: key)
        } else {
            if result == .modifiersHeld { next.awaitingNeutral = true }
            next.issue = "鍵盤交換尚未還原，請放開修飾鍵後重新檢查鍵盤。"
        }
    }
    private func saveJournal() -> Bool {
        // Compare values, not JSON byte order. Only cache a successful durable
        // save; changed ownership must still be persisted before HID mutation.
        guard persistedJournal != journal else { return true }
        if let damagedPrimary {
            let backup = journalURL.appendingPathExtension("unreadable")
            guard PrivateMappingJournal.load(journalURL) == damagedPrimary,
                  PrivateMappingJournal.load(backup) == damagedPrimary ||
                    (PrivateMappingJournal.isMissing(backup) && PrivateMappingJournal.write(damagedPrimary, to: backup)) else { return false }
            self.damagedPrimary = nil
        }
        if journal.originals.isEmpty {
            guard PrivateMappingJournal.remove(journalURL) else { return false }
            if defaults.object(forKey: journalKey) != nil { defaults.removeObject(forKey: journalKey) }
            persistedJournal = journal
            return true
        }
        guard let data = try? JSONEncoder().encode(journal) else { return false }
        guard PrivateMappingJournal.write(data, to: journalURL) else { return false }
        // Retain a legacy mirror for migration only; the durable file is authoritative.
        defaults.set(data, forKey: journalKey)
        persistedJournal = journal
        return true
    }
}
