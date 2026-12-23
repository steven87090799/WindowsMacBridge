import CoreGraphics
import IOKit.hidsystem
import BridgeCore

/// Input-thread confined. Translate only pointer events, never the held keyboard
/// modifier itself, so Ctrl+C, native right click and modifier releases stay independent.
struct MouseSelectionRewriter {
    static let events: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) |
        (1 << CGEventType.leftMouseUp.rawValue) | (1 << CGEventType.leftMouseDragged.rawValue)

    static func handles(_ type: CGEventType) -> Bool {
        type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged
    }

    private struct Press {
        var processID: Int64
        var stateID: Int64
        var target: ApplicationContext
        var commandSide: UInt64
        var dragModifiers: Modifiers?
    }
    // One physical stream plus the routing snapshot's bounded 32 producers.
    private var presses = [Press?](repeating: nil, count: 33)

    mutating func invalidate() {
        for i in presses.indices { presses[i] = nil }
    }

    /// Discovery or exit of another process must not split a held gesture.
    mutating func reconcileSources(from old: InputRoutingSnapshot, to new: InputRoutingSnapshot) {
        for index in presses.indices {
            guard let press = presses[index], press.processID > 0 else { continue }
            let original = old.producers.first { $0.processID == press.processID }
            let current = new.producers.first { $0.processID == press.processID }
            if original != current || current?.work.isCurrentWithoutWaiting != true {
                presses[index] = nil
            }
        }
    }

    @discardableResult
    mutating func apply(to event: CGEvent, origin: InputSourceClass,
                        configuration: EngineConfiguration, active: Bool, sourceModifiers: Modifiers? = nil) -> Bool {
        guard Self.handles(event.type), !EventRewriter.isGeneratedByBridge(event) else { return false }
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let state = event.getIntegerValueField(.eventSourceStateID)
        let effectiveOrigin: InputSourceClass = origin == .virtualPassThrough && pid == 0 && state == 1 &&
            configuration.acceptsDestinationHID ? .physicalFallback : origin
        let existing = presses.firstIndex { $0?.processID == pid && $0?.stateID == state }
        let previous = existing.flatMap { presses[$0] }
        if event.type == .leftMouseDown || event.type == .leftMouseUp {
            if let existing { presses[existing] = nil }
        }

        let recipient = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        guard active, configuration.enabled, configuration.sessionActive,
              allows(effectiveOrigin, configuration: configuration) else {
            if let existing { presses[existing] = nil }
            return false
        }
        let flags = InputEngine.modifiers(event.flags)
        var shiftForDrag = flags.contains(.shift)
        if case .remote(let index) = effectiveOrigin, !configuration.inputRouting.producers[index].independentFlags {
            // Released modifiers must not split a paired mouse-up. Only a new
            // click needs positive Ctrl evidence from this PID and state ID.
            if event.type == .leftMouseDown, sourceModifiers != flags { return false }
            shiftForDrag = shiftForDrag && sourceModifiers?.contains(.shift) == true
        }
        // WindowServer can omit the recipient on an intermediate drag. Do
        // not rewrite that event. Keep the intent only for the same Finder
        // stream; a later drop still requires positive recipient evidence.
        if recipient == 0, event.type == .leftMouseDragged, let existing, let previous,
           previous.target.bundleID == "com.apple.finder", previous.target == configuration.context {
            if previous.dragModifiers == nil {
                presses[existing]?.dragModifiers = shiftForDrag ? [.command, .option] : .option
            }
            return false
        }
        guard let context = DestinationSemanticPolicy.context(target: recipient,
                foreground: configuration.context, recipients: configuration.recipients),
              context.mode.allowsTranslation, !context.clipboardOnly else {
            if let existing { presses[existing] = nil }
            return false
        }

        let commandSide: UInt64
        if event.type == .leftMouseDown {
            // Only Ctrl or Ctrl+Shift; preserve Command, Option-drag and other chords.
            guard flags.subtracting(.shift) == .control,
                  let slot = presses.firstIndex(where: { $0 == nil }) else { return false }
            // Carry the physical side through mouse-up even if Ctrl is released
            // first. A remote source with aggregate flags has no side to infer.
            let left = event.flags.rawValue & UInt64(NX_DEVICELCTLKEYMASK) != 0
            let right = event.flags.rawValue & UInt64(NX_DEVICERCTLKEYMASK) != 0
            commandSide = (left ? UInt64(NX_DEVICELCMDKEYMASK) : 0) |
                (right ? UInt64(NX_DEVICERCMDKEYMASK) : 0)
            presses[slot] = Press(processID: pid, stateID: state, target: context, commandSide: commandSide)
        } else {
            // Keep the selected click's drag/up paired even if Ctrl is released first.
            // Another source or recipient cannot inherit the translated press.
            guard let previous, previous.target == context else {
                if let existing { presses[existing] = nil }
                return false
            }
            commandSide = previous.commandSide
        }
        var output = flags.subtracting(.control).union(.command)
        if context.bundleID == "com.apple.finder", let existing, event.type != .leftMouseDown {
            var drag = previous?.dragModifiers
            if event.type == .leftMouseDragged, drag == nil {
                // Windows Ctrl-drag copies; Ctrl+Shift-drag creates a shortcut.
                // Latch through drop even when the keyboard modifiers release first.
                drag = shiftForDrag ? [.command, .option] : .option
                presses[existing]?.dragModifiers = drag
            }
            if let drag { output = flags.subtracting([.control, .command, .shift]).union(drag) }
        }
        var translated = InputEngine.replacingModifiers(event.flags, with: output)
        if output.contains(.shift) {
            let shiftSides = UInt64(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK)
            translated.insert(CGEventFlags(rawValue: event.flags.rawValue & shiftSides))
        }
        if output.contains(.command) {
            translated.insert(CGEventFlags(rawValue: commandSide))
        }
        event.flags = translated
        event.setIntegerValueField(.eventSourceUserData, value: EventRewriter.generatedEventMarker)
        return true
    }

    private func allows(_ origin: InputSourceClass, configuration: EngineConfiguration) -> Bool {
        switch origin {
        case .physicalFallback, .universalControl:
            // A pointer event cannot identify which keyboard supplied Ctrl. Never
            // apply a device-specific preference to every mouse on the machine.
            return configuration.keyboardScope == .allKeyboards &&
                !configuration.deviceInputs.contains { $0.experience == .nativeMac }
        case .remote(let index):
            guard configuration.inputRouting.producers.indices.contains(index) else { return false }
            let producer = configuration.inputRouting.producers[index]
            guard producer.work.isCurrentWithoutWaiting else { return false }
            switch producer.semantics {
            case .windows: return true
            case .automatic: return producer.allowsAutomaticWindowsRules
            case .macOS, .alreadyTranslated: return false
            }
        case .bridgeOutput, .virtualPassThrough, .unknown: return false
        }
    }
}
