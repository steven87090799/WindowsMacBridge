import Foundation

public struct Modifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let control = Self(rawValue: 1)
    public static let command = Self(rawValue: 2)
    public static let option = Self(rawValue: 4)
    public static let shift = Self(rawValue: 8)
    public static let fn = Self(rawValue: 16)
}

/// Option represents Windows/Win throughout the app; Command represents Alt.
/// Native macOS outputs (for example Command+C) keep their original modifiers.
public enum WindowsKeyModifier: String, CaseIterable, Codable, Sendable {
    case option
    public var flag: Modifiers { .option }
    public var altFlag: Modifiers { .command }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let stored = try value.decode(String.self)
        // Read the former Command preference without disabling the user's other
        // settings. Every subsequent save writes the current Option mapping.
        guard stored == "option" || stored == "command" else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown Windows key modifier")
        }
        self = .option
    }
}

public enum ModifierSide: Int, CaseIterable, Sendable {
    case leftControl, rightControl, leftCommand, rightCommand
    case leftOption, rightOption, leftShift, rightShift
    public var group: Modifiers {
        switch self {
        case .leftControl, .rightControl: .control
        case .leftCommand, .rightCommand: .command
        case .leftOption, .rightOption: .option
        case .leftShift, .rightShift: .shift
        }
    }
    public var peer: Self { Self(rawValue: rawValue ^ 1)! }
}

public struct ModifierStateMachine: Sendable {
    private var sides: UInt8 = 0
    public private(set) var synchronized = true
    public init() {}
    public func isDown(_ side: ModifierSide) -> Bool { sides & (1 << side.rawValue) != 0 }
    public var aggregate: Modifiers {
        var value: Modifiers = []
        if sides & 0b00000011 != 0 { value.insert(.control) }
        if sides & 0b00001100 != 0 { value.insert(.command) }
        if sides & 0b00110000 != 0 { value.insert(.option) }
        if sides & 0b11000000 != 0 { value.insert(.shift) }
        return value
    }
    public mutating func observe(_ side: ModifierSide, down: Bool, aggregate: Modifiers) {
        // Aggregate-only transports cannot distinguish a peer release while the
        // group is held. Once the group is up, retire both sides even if another
        // modifier (e.g. Shift) keeps the whole keyboard from becoming neutral.
        if !down && !aggregate.contains(side.group) {
            sides &= ~((1 << side.rawValue) | (1 << side.peer.rawValue))
            return
        }
        if down { sides |= 1 << side.rawValue } else { sides &= ~(1 << side.rawValue) }
        let sideGroupDown = isDown(side) || isDown(side.peer)
        if sideGroupDown != aggregate.contains(side.group) { synchronized = false }
    }
    public mutating func invalidate() { synchronized = false }
    /// Only for transports whose event flags describe that producer's own state.
    public mutating func synchronizeAggregate(_ value: Modifiers) {
        // Preserve actual side edges. An aggregate flag can repair a missing group,
        // but must not relabel a known Right Control hold as Left Control.
        for shift in stride(from: 0, through: 6, by: 2) {
            let mask = UInt8(3) << shift
            let group = ModifierSide(rawValue: shift)!.group
            if !value.contains(group) { sides &= ~mask }
            else if sides & mask == 0 { sides |= UInt8(1) << shift }
        }
        synchronized = true
    }
    public mutating func reset() { sides = 0; synchronized = true }
}

public enum ApplicationMode: String, CaseIterable, Codable, Sendable {
    case macOS, terminal, remoteWindows, virtualMachine, game, ide, disabled
    public var allowsTranslation: Bool { self == .macOS || self == .terminal || self == .ide }
    public var title: String {
        switch self {
        case .macOS: "一般 App — Windows 操作"
        case .terminal: "Terminal — Windows 操作"
        case .remoteWindows: "Remote Session — Pass-through"
        case .virtualMachine: "Virtual Machine — Pass-through"
        case .game: "Game — 基本複製貼上"
        case .ide: "IDE — Windows 操作"
        case .disabled: "停用延伸規則 — 基本複製貼上"
        }
    }
}

public struct ApplicationContext: Equatable, Sendable {
    public var processID: Int32
    public var bundleID: String
    public var displayName: String
    public var mode: ApplicationMode
    public var executablePath: String
    public var isBrowser: Bool
    /// In-memory evidence of PID reuse, when provided by NSRunningApplication.
    public var launchTime: TimeInterval?
    public var clipboardOnly: Bool = false
    public func replacesProcess(_ previous: ApplicationContext) -> Bool {
        guard processID > 0, processID == previous.processID else { return false }
        if let launchTime, let earlier = previous.launchTime, launchTime != earlier { return true }
        return !bundleID.isEmpty && !previous.bundleID.isEmpty && bundleID != previous.bundleID
    }
    public init(processID: Int32 = 0, bundleID: String = "", displayName: String = "Unknown",
                mode: ApplicationMode = .disabled, executablePath: String = "", isBrowser: Bool = false) {
        self.processID = processID; self.bundleID = bundleID
        self.displayName = displayName; self.mode = mode
        self.executablePath = executablePath; self.isBrowser = isBrowser
    }
}

public enum KeyPhase: Sendable { case down, up, flagsChanged }
public struct KeyboardEvent: Sendable {
    public var phase: KeyPhase
    public var keyCode: UInt16
    public var modifiers: Modifiers
    public var isRepeat: Bool
    public var isOwnEvent: Bool
    public var modifierSide: ModifierSide?
    public var modifierDown: Bool?
    /// Monotonic CGEvent timestamp. Zero indicates unavailable transport evidence.
    public var timestamp: UInt64 = 0
    public var allowsTranslation = true
    /// The native adapter supplies the actual Finder cut-intent state. Offline
    /// rule previews retain the conditional move branch by default.
    public var finderMovePending = true
    public init(_ phase: KeyPhase, keyCode: UInt16, modifiers: Modifiers = [],
                isRepeat: Bool = false, isOwnEvent: Bool = false,
                modifierSide: ModifierSide? = nil, modifierDown: Bool? = nil) {
        self.phase = phase; self.keyCode = keyCode; self.modifiers = modifiers
        self.isRepeat = isRepeat; self.isOwnEvent = isOwnEvent
        self.modifierSide = modifierSide; self.modifierDown = modifierDown
    }
}

public struct Shortcut: Hashable, Sendable {
    public let keyCode: UInt16
    public let modifiers: Modifiers
    public init(keyCode: UInt16, modifiers: Modifiers) {
        self.keyCode = keyCode; self.modifiers = modifiers
    }
}
public struct ShortcutRule: Sendable {
    public let id: String
    public let input: Shortcut
    public let output: Shortcut
    public let action: ShortcutAction?
    public let isTextNavigation: Bool
    public init(id: String, input: Shortcut, output: Shortcut, action: ShortcutAction? = nil) {
        self.id = id; self.input = input; self.output = output
        self.action = action
        isTextNavigation = id.hasPrefix("text.") ||
            id.hasPrefix("karabiner.") && (32...41).contains(Int(id.dropFirst(10)) ?? -1)
    }
}

public enum EventDecision: Equatable, Sendable {
    case passThrough
    case suppress
    case rewrite(keyCode: UInt16, modifiers: Modifiers, ruleID: String)
    case emergencyPause
    case togglePassThrough
    case action(ShortcutAction, ruleID: String)
}

public enum FinderAction: String, Sendable, CaseIterable {
    case copy, cut, paste, open, rename, trash, permanentDelete, parentFolder, newFolder, goToFolder
}
public enum SystemAction: String, Sendable, CaseIterable { case openFinder, openSettings, activityMonitor }
public enum WindowAction: Equatable, Sendable {
    case close
}
public enum ShortcutAction: Equatable, Sendable {
    case textNavigation(TextNavigationAction)
    case terminalCopyOrInterrupt
    case finder(FinderAction)
    case system(SystemAction)
    case window(WindowAction)
    case screenshot(ScreenshotKind)
}
