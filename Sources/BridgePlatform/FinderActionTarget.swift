import ApplicationServices
import Foundation
import CryptoKit
import BridgeCore

/// Ephemeral, front-window-only evidence. AX and URL work stays on the AX
/// worker. The input thread only copies a reference, never a path or text.
final class FinderActionTarget: @unchecked Sendable {
    let focus: FinderFocus
    private let element: AXUIElement
    private let document: Data?
    private let selection: Set<Data>
    init(focus: FinderFocus, element: AXUIElement, document: Data?, selection: Set<Data>) {
        self.focus = focus; self.element = element; self.document = document; self.selection = selection
    }

    func matches(_ other: FinderActionTarget) -> Bool {
        focus == other.focus && document == other.document && selection == other.selection &&
            CFEqual(element, other.element)
    }

    private static func digest(_ string: String) -> Data {
        Data(SHA256.hash(data: Data(string.utf8)))
    }
    private static func focusedElement(_ app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
    private static func directory(_ window: AXUIElement) -> Data? {
        for attribute in [kAXDocumentAttribute, kAXURLAttribute] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, attribute as CFString, &value) == .success else { continue }
            let path = (value as? URL)?.absoluteString ?? (value as? String ?? "")
            if !path.isEmpty && path.utf8.count <= 16384 { return digest(path) }
        }
        return nil
    }

    static func capture(pid: Int32, window: AXUIElement) -> (target: FinderActionTarget, selection: [URL])? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.03)
        AXUIElementSetMessagingTimeout(window, 0.02)
        guard let initial = FocusedWindowTarget.read(from: app), CFEqual(window, initial),
              let element = focusedElement(app) else { return nil }
        let document = directory(window)
        var urls: [URL]? = []
        let focus = FinderFocusReader.read(pid: pid, selection: &urls)
        guard focus != .unknown, let urls,
              let final = FocusedWindowTarget.read(from: app), CFEqual(window, final),
              let current = focusedElement(app), CFEqual(element, current),
              document == directory(window) else { return nil }
        if FinderActionPolicy.inFileView(focus) && document == nil { return nil }
        let identities = Set(urls.map { digest($0.absoluteString) })
        guard identities.count == urls.count, focus != .files || !identities.isEmpty else { return nil }
        return (FinderActionTarget(focus: focus, element: element, document: document, selection: identities), urls)
    }
}
