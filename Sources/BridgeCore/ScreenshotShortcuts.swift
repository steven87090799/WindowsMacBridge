public enum ScreenshotKind: String, CaseIterable, Sendable { case region, activeWindow, fullScreen, fullScreenSave }
public enum PrintScreenBehavior: String, Codable, CaseIterable, Sendable {
    case snipping, fullScreenClipboard, passThrough
    public var title: String {
        switch self {
        case .snipping: "開啟框選截圖"
        case .fullScreenClipboard: "全螢幕複製"
        case .passThrough: "保留 F13／PrintScreen 原鍵"
        }
    }
}
public enum WindowsScreenshotShortcuts {
    public static func match(key: UInt16, modifiers: Modifiers, windowsKey: WindowsKeyModifier,
                             printScreen: PrintScreenBehavior) -> ScreenshotKind? {
        if key == 1 && modifiers == [windowsKey.flag, .shift] { return .region }
        guard key == 105, printScreen != .passThrough else { return nil }
        if modifiers.isEmpty { return printScreen == .snipping ? .region : .fullScreen }
        if modifiers == windowsKey.altFlag { return .activeWindow }
        if modifiers == windowsKey.flag { return .fullScreenSave }
        return nil
    }
}
