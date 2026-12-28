import AppKit
import Security
import CryptoKit
import BridgeCore

extension SourceWorkToken {
    /// For queued work only. The input callback reads the atomic gates without a syscall.
    public var validForAsyncWork: Bool {
        guard isCurrent else { return false }
        if producerProcessID == 0 { return producerSession == 0 }
        return producerProcessID > 0 && RemoteProcessResolver.birth(producerProcessID) == producerSession && isCurrent
    }
}

public struct RemoteProcessIdentity: Equatable, Sendable {
    public var pid: Int32
    public var birth: UInt64
    public var path: String
    public var signingID: String
    public var teamID: String
    public var signatureValid: Bool
    public var stableID: String {
        // No PID, typed key or raw serial is persisted. Unsigned producers are path-bound.
        let value = signingID + "|" + teamID + "|" + path
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public init(pid: Int32, birth: UInt64, path: String, signingID: String, teamID: String, signatureValid: Bool) {
        self.pid = pid; self.birth = birth; self.path = path; self.signingID = signingID
        self.teamID = teamID; self.signatureValid = signatureValid
    }
}
public struct RemoteAdapterDescriptor: Sendable {
    public var transport: RemoteTransport = .generic
    public var confidence: InputConfidence = .unknown
    public var independentFlags = false
    public var kind: ProducerKind = .remote
}
public enum RemoteAdapterCatalog {
    private static let googleHosts = ["com.google.chromeremotedesktop.me2me-host",
                                      "com.google.chrome_remote_desktop.remoting_me2me_host",
                                      "com.google.chrome.remote_desktop.remote-assistance-host-v2"]

    public static func classify(_ p: RemoteProcessIdentity) -> RemoteAdapterDescriptor {
        if p.signatureValid && p.signingID == "com.apple.universalcontrol" && p.path.hasPrefix("/System/Library/") {
            return .init(confidence: .known, kind: .universalControl)
        }
        // The receiving Mac's Screen Sharing host injects the VNC keyboard
        // events. Its signed identity identifies the transport, not whether
        // the client has already converted a particular shortcut to Command.
        if p.signatureValid && p.signingID == "com.apple.screensharing.agent" &&
            p.path.hasPrefix("/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/") {
            return .init(transport: .vnc, confidence: .known)
        }
        // Chromium's mac input injector sets its OWN modifier flags on each CGEvent.
        // IDs and signing team were checked against the installed Google host, not Chrome.
        if p.signatureValid && p.teamID == "EQHXZ8M8AV" && googleHosts.contains(p.signingID) {
            return .init(transport: .googleRemoteDesktop, confidence: .known, independentFlags: true)
        }
        // These IDs identify software, not proof that a viewer is an incoming host.
        // Automatic remains pass-through; actual source PID observation/calibration is required.
        let candidates: [String: RemoteTransport] = [
            "com.microsoft.rdc.macos": .microsoftRemoteDesktop, "com.p5sys.jump.mac.viewer": .jumpDesktop,
            "com.p5sys.jump.mac.viewer.web": .jumpDesktop, "com.anydesk.AnyDesk": .anyDesk,
            "com.philandro.anydesk": .anyDesk,
            "com.teamviewer.TeamViewer": .teamViewer, "tv.parsec.www": .parsec,
            "com.carriez.RustDesk": .rustDesk, "com.nomachine.nxdock": .noMachine,
            "com.realvnc.vncviewer": .vnc]
        if p.signatureValid, let transport = candidates[p.signingID] {
            return .init(transport: transport, confidence: .likely)
        }
        return .init()
    }
    /// Retry only a previously unclassified instance. The exit watcher still
    /// belongs to that exact process and its signing context may now be ready.
    static func verifiedUpgrade(from prior: RemoteProcessIdentity,
                                to current: RemoteProcessIdentity) -> RemoteAdapterDescriptor? {
        guard prior.pid == current.pid, prior.birth == current.birth, prior.path == current.path,
              prior.pid > 0, prior.birth > 0, !prior.path.isEmpty, current.signatureValid,
              classify(prior).confidence == .unknown else { return nil }
        let updated = classify(current)
        return updated.confidence == .known ? updated : nil
    }

    private static let discoveryMarkers = [
        "ChromeRemoteDesktopHost.app/", "UniversalControl.app/", "remoting_me2me_host", "AnyDesk.app/",
        "TeamViewer", "RustDesk.app/", "Jump Desktop", "Microsoft Remote Desktop", "Windows App.app/",
        "Parsec.app/", "Splashtop", "NoMachine", "VNC", "ScreensharingAgent.bundle/"]
    /// Runs for every process path in a discovery scan; executable paths are
    /// not localized text, so a plain case-insensitive match avoids ICU per path.
    static func discoveryCandidate(_ path: String) -> Bool {
        discoveryMarkers.contains { path.range(of: $0, options: .caseInsensitive) != nil }
    }
    /// A hint can schedule one extra background lookup, never authorize a key.
    static func hasIncompleteHostIdentity(_ identity: RemoteProcessIdentity) -> Bool {
        guard identity.pid > 0, identity.birth > 0, !identity.path.isEmpty else { return false }
        let google = googleHosts.contains(identity.signingID)
        guard !identity.signatureValid || identity.signingID.isEmpty ||
            (google && identity.teamID.isEmpty) else { return false }
        return google || discoveryCandidate(identity.path)
    }
}
public enum RemoteProcessResolver {
    public static func birth(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }
    private static func path(_ pid: Int32) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN; that C expression is not imported by Swift.
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    public static func identity(_ pid: Int32) -> RemoteProcessIdentity? {
        guard let start = birth(pid), let executable = path(pid) else { return nil }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var identifier = "", team = "", valid = false
        if SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code {
            var information: CFDictionary?
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
               SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
               let values = information as? [String: Any] {
                identifier = values[kSecCodeInfoIdentifier as String] as? String ?? ""
                team = values[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
                valid = SecCodeCheckValidity(code, [], nil) == errSecSuccess
            }
        }
        guard birth(pid) == start else { return nil }
        return .init(pid: pid, birth: start, path: executable, signingID: identifier, teamID: team, signatureValid: valid)
    }
    static func discover() -> [Int32] {
        var values = [Int32](repeating: 0, count: 4096)
        let bytes = proc_listallpids(&values, Int32(values.count * MemoryLayout<Int32>.size))
        guard bytes > 0 else { return [] }
        var result = [Int32]()
        for pid in values.prefix(min(Int(bytes), values.count)) where pid > 0 {
            if let executable = path(pid), RemoteAdapterCatalog.discoveryCandidate(executable) {
                result.append(pid); if result.count == 32 { break }
            }
        }
        return result
    }
    /// Explicit CLI diagnostics only. Reads producer metadata; never starts a tap or posts input.
    public static func metadataReport() -> String {
        let rows: [[String: Any]] = discover().compactMap { pid in
            guard let p = identity(pid) else { return nil }
            let a = RemoteAdapterCatalog.classify(p)
            return ["pid": p.pid, "signingID": p.signingID, "teamID": p.teamID, "signatureValid": p.signatureValid,
                    "transport": a.transport.rawValue, "confidence": a.confidence.rawValue, "independentFlags": a.independentFlags,
                    "kind": String(describing: a.kind), "observedIncomingInput": false, "physicallyVerified": false]
        }
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: true)
        let report: [String: Any] = ["metadataOnly": true, "tapStarted": false, "eventPosted": false, "sources": rows,
                                    "createdTestEventPID": event?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1,
                                    "createdTestEventState": event?.getIntegerValueField(.eventSourceStateID) ?? -999]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
public struct RemoteCalibrationResult: Sendable {
    public let identity: String, processID: Int32, session: UInt64
    public let semantics: RemoteSemantics
    public let requestID: UInt64
}
/// Armed explicitly, records only whether ONE Ctrl+C became Control or Command, never text.
public final class RemoteCalibrationInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: (String, Int32, UInt64, UInt64, SourceWorkGate?)?
    private var result: RemoteCalibrationResult?
    private var sequence: UInt64 = 0
    public init() {}
    @discardableResult public func arm(identity: String, processID: Int32, session: UInt64,
                                      validity: SourceWorkGate? = nil) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        sequence &+= 1
        armed = (identity, processID, session, sequence, validity); result = nil
        return sequence
    }
    public func cancel() { lock.lock(); armed = nil; result = nil; lock.unlock() }
    /// Returns true when this event completed the armed calibration, so the
    /// host is woken for that result rather than by every key edge.
    @discardableResult
    public func observe(processID: Int32, key: UInt16, phase: KeyPhase, flags: Modifiers, repeatKey: Bool) -> Bool {
        guard phase == .down && key == 8 && !repeatKey, lock.try() else { return false }
        defer { lock.unlock() }
        guard let (identity, pid, session, requestID, validity) = armed, pid == processID,
              validity?.isCurrentWithoutWaiting ?? true else { return false }
        let semantics: RemoteSemantics
        if flags == .control { semantics = .windows }
        else if flags == .command { semantics = .alreadyTranslated }
        else { return false }
        result = .init(identity: identity, processID: pid, session: session, semantics: semantics, requestID: requestID)
        armed = nil
        return true
    }
    public func take() -> RemoteCalibrationResult? {
        lock.lock(); defer { lock.unlock() }; let value = result; result = nil; return value
    }
}
public struct RemoteSourceStatus: Equatable, Identifiable, Sendable {
    public var id: String { identity + ".\(processID)" }
    public let identity: String, displayName: String
    public let processID: Int32, session: UInt64
    public let transport: RemoteTransport, confidence: InputConfidence, semantics: RemoteSemantics
    public let detectedTransport: RemoteTransport
    public var googleTransportConflict: Bool {
        confidence == .known && detectedTransport == .googleRemoteDesktop && transport != detectedTransport
    }
    public let observedInput: Bool, learned: Bool
    public init(identity: String, displayName: String, processID: Int32, session: UInt64,
                transport: RemoteTransport, confidence: InputConfidence, semantics: RemoteSemantics,
                observedInput: Bool, learned: Bool, detectedTransport: RemoteTransport? = nil) {
        self.identity = identity; self.displayName = displayName; self.processID = processID; self.session = session
        self.transport = transport; self.confidence = confidence; self.semantics = semantics
        self.detectedTransport = detectedTransport ?? transport
        self.observedInput = observedInput; self.learned = learned
    }
    public var support: InputSupportLevel {
        confidence == .known ? .detected : (semantics == .automatic ? .unknown : .generic)
    }
}
/// Single bounded metadata job. Workspace events and the existing lifecycle tick feed it;
/// no per-key task, subprocess, AX query or process lookup enters the keyboard callback.
@MainActor public final class RemoteSourceRegistry {
    struct Entry {
        let identity: RemoteProcessIdentity
        let adapter: RemoteAdapterDescriptor
        var producer: RemoteProducer
        var observed = false
        private(set) var evaluatedAfterInput = false

        mutating func takeKeyboardRetry() -> Bool {
            guard observed, !evaluatedAfterInput, adapter.confidence == .unknown else { return false }
            evaluatedAfterInput = true
            return RemoteAdapterCatalog.hasIncompleteHostIdentity(identity)
        }
    }
    private var entries: [Entry] = []
    /// One kqueue exit source per tracked producer (bounded by `entries`).
    /// Producer death revokes its work gate and releases its held keys at once,
    /// instead of waiting for an unrelated key edge or App notification; Chrome
    /// Remote Desktop's host is a daemon that NSWorkspace never reports.
    private var exitSources: [Int32: any DispatchSourceProcess] = [:]
    private var preferences: [RemoteSourcePreference] = []
    private var pending = [InputProducerInbox.Observation]()
    private var active = false, resolving = false
    private var epoch: UInt64 = 0, revision: UInt64 = 0
    private var discoveryRequested = false
    public private(set) var snapshot = InputRoutingSnapshot()
    public private(set) var statuses: [RemoteSourceStatus] = []
    public var onChange: (() -> Void)?
    public init() {}
    public func configure(active: Bool, preferences: [RemoteSourcePreference]) {
        // Foreground changes invalidate action frames in RemoteSourceRouter;
        // they do not change process identity or require another process scan.
        if self.active != active {
            epoch &+= 1; self.active = active
            for entry in entries { entry.producer.work.invalidate() }
            entries.removeAll(); pending.removeAll(); snapshot = .init(); statuses = []
            for source in exitSources.values { source.cancel() }
            exitSources.removeAll()
            discoveryRequested = active; onChange?()
            if active { maintain([]) }
        }
        guard self.preferences != preferences else { return }
        self.preferences = Array(preferences.prefix(32)); revision &+= 1
        for i in entries.indices {
            let pref = self.preferences.first { $0.identity == entries[i].identity.stableID }
            let semantics = pref?.semantics ?? .automatic
            let transport = pref?.transport == .generic ? entries[i].adapter.transport : (pref?.transport ?? entries[i].adapter.transport)
            if entries[i].producer.semantics != semantics || entries[i].producer.transport != transport {
                entries[i].producer.work.invalidate()
                entries[i].producer = producer(entries[i].identity, adapter: entries[i].adapter)
            }
        }
        publish()
    }
    public func applicationLaunched(_ pid: Int32, path: String?) {
        guard active, pid > 0, let path, RemoteAdapterCatalog.discoveryCandidate(path) else { return }
        maintain(observations: [.init(processID: pid, isKeyboard: false)])
    }
    public func discover() { guard active else { return }; discoveryRequested = true; maintain([]) }
    /// The host process can survive a viewer reconnect. Only a user signal
    /// proves an otherwise invisible hand-off; never infer one from typed data.
    @discardableResult public func endPendingWork(for source: RemoteSourceStatus) -> Bool {
        guard active, let index = entries.firstIndex(where: { $0.producer.processID == source.processID }),
              let replacement = Self.replacingWork(of: entries[index].producer, for: source,
                                                   revision: revision &+ 1) else { return false }
        revision &+= 1
        entries[index].producer = replacement
        entries[index].observed = false
        publish()
        return true
    }
    static func replacingWork(of current: RemoteProducer, for source: RemoteSourceStatus,
                              revision: UInt64) -> RemoteProducer? {
        guard current.kind == .remote, current.identity == source.identity,
              current.processID == source.processID, current.session == source.session,
              current.work.isCurrent else { return nil }
        current.work.invalidate()
        return RemoteProducer(processID: current.processID, identity: current.identity, session: current.session,
            revision: revision, transport: current.transport, confidence: current.confidence,
            semantics: current.semantics, independentFlags: current.independentFlags, kind: current.kind)
    }
    public func maintain(_ observedPIDs: [Int32]) {
        maintain(observations: observedPIDs.map { .init(processID: $0, isKeyboard: true) })
    }

    /// A key can arrive after discovery or pointer lookup starts. Once the PID is
    /// registered, the next lookup skips it, so merge that evidence before publishing.
    static func takeKeyboardEvidence(for pid: Int32, requested: Set<Int32>,
                                     pending: inout [InputProducerInbox.Observation]) -> Bool {
        guard let i = pending.firstIndex(where: { $0.processID == pid }) else { return requested.contains(pid) }
        let observation = pending.remove(at: i)
        return observation.isKeyboard || requested.contains(pid)
    }

    public func maintain(observations: [InputProducerInbox.Observation]) {
        guard active else { return }
        var changed = false
        // Fallback for a missed exit event; the exit sources are the primary signal.
        for i in entries.indices.reversed() where RemoteProcessResolver.birth(entries[i].identity.pid) != entries[i].identity.birth {
            retireEntry(at: i)
            changed = true
        }
        for observation in observations.prefix(16) where observation.processID != ProcessInfo.processInfo.processIdentifier {
            let pid = observation.processID
            if let i = entries.firstIndex(where: { $0.identity.pid == pid }) {
                if observation.isKeyboard && !entries[i].observed { entries[i].observed = true; changed = true }
            } else if let i = pending.firstIndex(where: { $0.processID == pid }) {
                if observation.isKeyboard { pending[i] = observation }
            } else if pending.count < 16 { pending.append(observation) }
        }
        if changed { publish() }
        guard !resolving else { return }
        // Signing metadata can be unavailable while a host is starting. Give
        // an actually observed candidate one targeted recheck per lifetime.
        // Reserve the first slots for new producers, and never poll on key edges.
        var keyboardRetries = [Int32]()
        for i in entries.indices {
            if pending.count + keyboardRetries.count >= 32 { break }
            if entries[i].takeKeyboardRetry() { keyboardRetries.append(entries[i].identity.pid) }
        }
        guard !pending.isEmpty || discoveryRequested || !keyboardRetries.isEmpty else { return }
        let requested = pending; pending.removeAll(); let discover = discoveryRequested; discoveryRequested = false
        let retry = keyboardRetries + (discover ? entries.filter { $0.adapter.confidence == .unknown }.map { $0.identity.pid } : [])
        let known = Set(entries.map { $0.identity.pid }).subtracting(retry)
        let jobEpoch = epoch; resolving = true
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                var ids = [Int32]()
                for pid in requested.map(\.processID) + retry + (discover ? RemoteProcessResolver.discover() : []) where !known.contains(pid) && !ids.contains(pid) {
                    ids.append(pid); if ids.count == 32 { break }
                }
                return ids.compactMap { RemoteProcessResolver.identity($0) }
            }.value
            guard let self else { return }; self.resolving = false
            guard self.active && self.epoch == jobEpoch else { self.maintain([]); return }
            let keyboardPIDs = Set(requested.filter(\.isKeyboard).map(\.processID))
            for identity in result where RemoteProcessResolver.birth(identity.pid) == identity.birth {
                let observed = Self.takeKeyboardEvidence(for: identity.pid, requested: keyboardPIDs, pending: &self.pending)
                self.register(identity, observedKeyboard: observed)
            }
            self.publish(); self.maintain([])
        }
    }
    private func register(_ identity: RemoteProcessIdentity, observedKeyboard: Bool) {
        if let i = entries.firstIndex(where: { $0.identity.pid == identity.pid }) {
            if entries[i].identity.birth == identity.birth {
                if observedKeyboard { entries[i].observed = true }
                if let updated = RemoteAdapterCatalog.verifiedUpgrade(from: entries[i].identity, to: identity) {
                    let observed = entries[i].observed
                    entries[i].producer.work.invalidate()
                    revision &+= 1
                    entries[i] = Entry(identity: identity, adapter: updated,
                        producer: producer(identity, adapter: updated), observed: observed)
                }
                return
            }
            retireEntry(at: i)
        }
        let adapter = RemoteAdapterCatalog.classify(identity)
        let source = producer(identity, adapter: adapter)
        var replacement: Int?
        if entries.count >= 32 {
            // The bounded discovery list may already contain uncalibrated candidates.
            guard source.confidence == .known || source.semantics != .automatic,
                  let i = entries.firstIndex(where: { $0.producer.confidence != .known && $0.producer.semantics == .automatic }) else { return }
            replacement = i
        }
        // Confirm the new watch before displacing a live candidate. A delayed
        // exit for a reused PID must leave the replacement process's watch intact.
        guard watch(identity) else { return }
        if let replacement { retireEntry(at: replacement) }
        entries.append(.init(identity: identity, adapter: adapter, producer: source, observed: observedKeyboard))
    }
    private func retireEntry(at index: Int) {
        let entry = entries.remove(at: index)
        entry.producer.work.invalidate()
        unwatch(entry.identity.pid)
    }
    private func watch(_ identity: RemoteProcessIdentity) -> Bool {
        let pid = identity.pid, birth = identity.birth
        unwatch(pid)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.producerExited(pid: pid, birth: birth) }
        }
        exitSources[pid] = source
        source.resume()
        // An exit before registration produces no event; recheck after arming.
        guard RemoteProcessResolver.birth(pid) == birth else { unwatch(pid); return false }
        return true
    }
    private func unwatch(_ pid: Int32) {
        exitSources.removeValue(forKey: pid)?.cancel()
    }
    private func producerExited(pid: Int32, birth: UInt64) {
        guard let index = entries.firstIndex(where: { $0.identity.pid == pid && $0.identity.birth == birth }) else { return }
        retireEntry(at: index)
        publish()
    }
    var watchedProducerCount: Int { exitSources.count }
    private func producer(_ identity: RemoteProcessIdentity, adapter: RemoteAdapterDescriptor) -> RemoteProducer {
        let pref = preferences.first { $0.identity == identity.stableID }
        return .init(processID: identity.pid, identity: identity.stableID, session: identity.birth, revision: revision,
                     transport: pref?.transport == .generic ? adapter.transport : (pref?.transport ?? adapter.transport),
                     confidence: adapter.confidence, semantics: pref?.semantics ?? .automatic,
                     independentFlags: adapter.independentFlags, kind: adapter.kind)
    }
    private func publish() {
        snapshot = .init(producers: entries.map(\.producer),
                         observedProducerPIDs: Set(entries.lazy.filter(\.observed).map(\.identity.pid)))
        statuses = entries.filter { $0.adapter.kind == .remote }.map { e in
            .init(identity: e.identity.stableID, displayName: e.identity.signingID.isEmpty ? URL(fileURLWithPath: e.identity.path).lastPathComponent : e.identity.signingID,
                  processID: e.identity.pid, session: e.identity.birth, transport: e.producer.transport,
                  confidence: e.adapter.confidence, semantics: e.producer.semantics, observedInput: e.observed,
                  learned: preferences.first { $0.identity == e.identity.stableID }?.learned ?? false,
                  detectedTransport: e.adapter.transport)
        }
        onChange?()
    }
}
