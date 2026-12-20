import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem
import BridgeCore
import ApplicationServices

final class NativeKeyboardObservationContext: @unchecked Sendable {
    weak var owner: NativeMacBookKeyboardBackend?
    init(_ owner: NativeMacBookKeyboardBackend) { self.owner = owner }
}

/// Final cleanup may be transferred to the main queue. The retained context
/// keeps queued native callbacks safe after the backend's final release.
private struct NativeKeyboardObservation: @unchecked Sendable {
    let port: IONotificationPortRef
    let context: NativeKeyboardObservationContext
    var iterators: [io_iterator_t] = []
    var terminationIterator: io_iterator_t?
    func close() {
        context.owner = nil
        IONotificationPortSetDispatchQueue(port, nil)
        IONotificationPortDestroy(port)
        for iterator in iterators { IOObjectRelease(iterator) }
    }
}

/// Apple TN2450 service properties. The client cannot receive a keyboard event stream.
@MainActor public final class NativeMacBookKeyboardBackend: MacBookKeyboardMappingBackend {
    public let portable: Bool
    private var cachedBootID = ""
    public var bootID: String {
        if cachedBootID.isEmpty { cachedBootID = Self.readBootID() }
        return cachedBootID
    }
    private var terminatedIDs: [UInt64] = []
    public var keysNeutral: Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        guard flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift, .maskSecondaryFn]).isEmpty else { return false }
        return !(UInt16(0)..<128).contains { $0 != 57 && CGEventSource.keyState(.hidSystemState, key: $0) }
    }
    private let client: IOHIDEventSystemClient
    private var handles: [UInt64: IOHIDServiceClient] = [:]
    private var observation: NativeKeyboardObservation?
    var observationContext: NativeKeyboardObservationContext? { observation?.context }
    private var change: (@MainActor () -> Void)?
    private var queued = false
    private static let sourceKey = "HIDKeyboardModifierMappingSrc"
    private static let destinationKey = "HIDKeyboardModifierMappingDst"
    deinit {
        guard let observation else { return }
        if Thread.isMainThread { observation.close() }
        else { DispatchQueue.main.async { observation.close() } }
    }
    public init() {
        client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if battery != 0 {
            portable = (IORegistryEntryCreateCFProperty(battery, "BatteryInstalled" as CFString,
                kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.boolValue == true
            IOObjectRelease(battery)
        } else { portable = false }
    }
    private static func readBootID() -> String {
        var size = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0 && (1...128).contains(size) {
            var bytes = [CChar](repeating: 0, count: size)
            return sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 ?
                String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        } else { return "" }
    }
    /// Apple Silicon portables publish well over 100 non-keyboard event services
    /// (sensors, buttons, lid). Bound the scan and the keyboard rows separately;
    /// counting every service against the keyboard bound disabled the swap there.
    static let serviceScanLimit = 4096
    static let keyboardServiceLimit = 128
    public func services() -> [MacBookKeyboardService]? {
        handles.removeAll(keepingCapacity: true)
        guard let all = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient],
              all.count <= Self.serviceScanLimit else { return nil }
        let keyboards = all.filter {
            IOHIDServiceClientConformsTo($0, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Keyboard)) != 0
        }
        guard keyboards.count <= Self.keyboardServiceLimit else { return nil }
        return keyboards.compactMap { service in
            guard let id = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { return nil }
            func property(_ key: String) -> Any? { IOHIDServiceClientCopyProperty(service, key as CFString) }
            handles[id.uint64Value] = service
            let identity = MacBookKeyboardIdentity(registryID: id.uint64Value,
                builtIn: (property(kIOHIDBuiltInKey) as? NSNumber)?.boolValue == true,
                vendorID: (property(kIOHIDVendorIDKey) as? NSNumber)?.intValue ?? 0,
                transport: property(kIOHIDTransportKey) as? String ?? "",
                product: property(kIOHIDProductKey) as? String ?? "",
                virtual: (property("VirtualHIDDevice") as? NSNumber)?.boolValue == true)
            return MacBookKeyboardService(identity: identity,
                userMapping: Self.decode(property(kIOHIDUserKeyUsageMapKey)),
                modifierMapping: Self.decode(property(kIOHIDKeyboardModifierMappingPairsKey)))
        }
    }
    private static func registryMetadata(_ id: UInt64) -> (className: String, fnUsage: UInt64?) {
        guard let matching = IORegistryEntryIDMatching(id) else { return ("", nil) }
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != 0 else { return ("", nil) }
        defer { IOObjectRelease(entry) }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        return (property(kIOClassKey) as? String ?? "",
            fnUsage(page: property("FnModifierUsagePage"), usage: property("FnModifierUsage")))
    }
    static func fnUsage(page: Any?, usage: Any?) -> UInt64? {
        func component(_ value: Any?) -> UInt64? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: n.objCType)),
                  n.int64Value > 0, n.uint64Value <= 0xffff else { return nil }
            return n.uint64Value
        }
        guard let page = component(page), let usage = component(usage) else { return nil }
        return page << 32 | usage
    }
    // TN2450 specifies UserKeyMapping with HIDKeyboardModifierMappingSrc/Dst.
    // The system ModifierMappingPairs table is read only for conflict detection.
    public func confirmedRemoved(serviceID: UInt64) -> Bool {
        guard let index = terminatedIDs.firstIndex(of: serviceID) else { return false }
        terminatedIDs.remove(at: index)
        return true
    }
    public func write(_ mapping: [NativeKeyMapping], replacing expected: MacBookKeyboardService) -> MacBookMappingWrite {
        let id = expected.identity.registryID
        guard MacBookFnControlMapping.valid(mapping), expected.identity.isLocalMacBookKeyboard(portable: portable),
              let service = handles[id], let registryID = IOHIDServiceClientGetRegistryID(service) as? NSNumber,
              registryID.uint64Value == id else { return .conflict }
        let value = mapping.map { [Self.sourceKey: NSNumber(value: $0.source),
                                  Self.destinationKey: NSNumber(value: $0.destination)] }
        // macOS exposes no compare-and-swap for UserKeyMapping. Read both
        // tables on the very handle being mutated and check neutrality last.
        guard let user = expected.userMapping, let modifiers = expected.modifierMapping,
              Self.decode(IOHIDServiceClientCopyProperty(service, kIOHIDUserKeyUsageMapKey as CFString)) == user,
              Self.decode(IOHIDServiceClientCopyProperty(service, kIOHIDKeyboardModifierMappingPairsKey as CFString)) == modifiers,
              keysNeutral else { return .conflict }
        return IOHIDServiceClientSetProperty(service, kIOHIDUserKeyUsageMapKey as CFString, value as CFArray)
            ? .submitted : .rejected
    }
    static func decode(_ value: Any?) -> [NativeKeyMapping]? {
        guard let value else { return [] }
        guard let pairs = value as? [[String: Any]], pairs.count <= MacBookFnControlMapping.maximumPairs else { return nil }
        var result: [NativeKeyMapping] = []
        for pair in pairs {
            guard Set(pair.keys) == [sourceKey, destinationKey],
                  let source = pair[sourceKey] as? NSNumber, let destination = pair[destinationKey] as? NSNumber,
                  CFGetTypeID(source) != CFBooleanGetTypeID(), CFGetTypeID(destination) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: source.objCType)),
                  !["f", "d"].contains(String(cString: destination.objCType)),
                  source.int64Value >= 0, destination.int64Value >= 0,
                  !result.contains(where: { $0.source == source.uint64Value }) else { return nil }
            result.append(NativeKeyMapping(source.uint64Value, destination.uint64Value))
        }
        return result
    }
    public func observeChanges(_ action: @escaping @MainActor () -> Void) -> Bool {
        stopObserving()
        guard let created = IONotificationPortCreate(kIOMainPortDefault) else { return false }
        let context = NativeKeyboardObservationContext(self)
        observation = NativeKeyboardObservation(port: created, context: context)
        change = action
        IONotificationPortSetDispatchQueue(created, .main)
        for notification in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            // Kernel built-in services only; never Universal Control's virtual services.
            guard let matching = IOServiceMatching("IOHIDEventService") else { stopObserving(); return false }
            let properties = [kIOHIDBuiltInKey: true] as CFDictionary
            let propertyKey = kIOPropertyMatchKey as CFString
            // Unmanaged does not retain its argument. The optimizer may release a
            // temporary bridged NSString before CFDictionarySetValue reads its hash.
            withExtendedLifetime((propertyKey, properties)) {
                CFDictionarySetValue(matching, Unmanaged.passUnretained(propertyKey).toOpaque(),
                                     Unmanaged.passUnretained(properties).toOpaque())
            }
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(created, notification, matching, { pointer, iterator in
                MainActor.assumeIsolated {
                    let owner = pointer.flatMap { Unmanaged<NativeKeyboardObservationContext>.fromOpaque($0).takeUnretainedValue().owner }
                    while case let service = IOIteratorNext(iterator), service != 0 {
                        var id: UInt64 = 0
                        if let owner, owner.observation?.terminationIterator == iterator,
                           IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS, id != 0,
                           !owner.terminatedIDs.contains(id) {
                            // Prefer recent receipts. Eviction can only retain an
                            // old journal until it can be safely resolved.
                            if owner.terminatedIDs.count == NativeMacBookKeyboardBackend.keyboardServiceLimit {
                                owner.terminatedIDs.removeFirst()
                            }
                            owner.terminatedIDs.append(id)
                        }
                        IOObjectRelease(service)
                    }
                    owner?.scheduleChange()
                }
            }, Unmanaged.passUnretained(context).toOpaque(), &iterator)
            guard result == KERN_SUCCESS else {
                if iterator != 0 { IOObjectRelease(iterator) }
                stopObserving(); return false
            }
            if notification == kIOTerminatedNotification { observation?.terminationIterator = iterator }
            observation?.iterators.append(iterator)
            while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
        }
        return true
    }
    private func scheduleChange() {
        guard !queued, let context = observation?.context else { return }
        queued = true
        DispatchQueue.main.async { [weak self, weak context] in
            guard let self, let context, observation?.context === context else { return }
            queued = false; change?()
        }
    }
    public func stopObserving() {
        change = nil; queued = false
        observation?.close(); observation = nil
    }
    public func diagnosticReport() -> String {
        guard let all = services() else { return "Native Fn/Control: keyboard service inventory unavailable; no mapping started." }
        let candidates = all.filter { $0.identity.isLocalMacBookKeyboard(portable: portable) }
        func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }
        func pairs(_ value: [NativeKeyMapping]?) -> String {
            guard let value else { return "malformed/unsupported" }
            return "[" + value.map { "\(hex($0.source))->\(hex($0.destination))" }.joined(separator: ", ") + "]"
        }
        let rows = all.map { row in
            let id = row.identity
            let target = id.isLocalMacBookKeyboard(portable: portable)
            // Diagnostic-only metadata reads; normal focus/configuration changes
            // do not add IORegistry queries or physical event observation.
            let metadata = Self.registryMetadata(id.registryID)
            return "service=\(hex(id.registryID)) class=\(metadata.className) product=\(String(id.product.prefix(128))) " +
                "transport=\(String(id.transport.prefix(64))) builtIn=\(id.builtIn) mappingTarget=\(target) " +
                "reportedFnUsage=\(metadata.fnUsage.map(hex) ?? "unavailable")\n" +
                "  UserKeyMapping=\(pairs(row.userMapping)); ModifierMappingPairs=\(pairs(row.modifierMapping))"
        }
        return (["Native Fn/Control: portable=\(portable), local physical candidates=\(candidates.count), keyboard services=\(all.count)."] + rows + [
            "Property readback only: physical Fn/Control behavior and event routing are NOT verified.",
            "Virtual/Universal Control/external services are excluded; no mapping or input capture started."
        ]).joined(separator: "\n")
    }
}
