import AppKit
import HIDProtocol
import Security
import CryptoKit

/// Explicit setup only. No polling, automatic elevation or permission changes.
@MainActor enum BundledBackendInstaller {
    static var available: Bool {
        guard let resources = Bundle.main.resourceURL else { return false }
        return FileManager.default.fileExists(atPath: resources.appendingPathComponent("BackendPayload/InstallBackend.sh").path)
    }
    /// Display eligibility only. Every privileged operation independently
    /// authenticates the running code, launcher and staged App.
    static var distributionSupportsSetup: Bool {
        available && Bundle.main.object(forInfoDictionaryKey: "WMBDistribution") as? String == "public" &&
            Bundle.main.object(forInfoDictionaryKey: "WMBPublisherTeamID") as? String != nil
    }
    static var needsInstallation: Bool {
        let runtimeURL = URL(fileURLWithPath: HIDService.root + "/WindowsMacBridge.app")
        let runtime = Bundle(url: runtimeURL)
        return Bundle.main.bundleURL.standardizedFileURL.path != "/Applications/WindowsMacBridge.app" ||
            runtime?.object(forInfoDictionaryKey: "CFBundleVersion") as? String != AppBuildInfo.current.buildNumber ||
            !runtimeIdentityMatches ||
            FileManager.default.fileExists(atPath: HIDService.root + "/BridgeHIDHelper.app") ||
            !FileManager.default.fileExists(atPath: HIDService.root + "/controller.plist") ||
            !FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/local.WindowsMacBridge.HIDHelper.plist")
    }
    private static let runtimeIdentityMatches: Bool = {
        guard let current = PermissionStatus.codeIdentity else { return false }
        return signedHash(URL(fileURLWithPath: HIDService.root + "/WindowsMacBridge.app")) == current
    }()
    private static func signedHash(_ url: URL) -> String? {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], let hash = values[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }
    // Load the exact launcher bytes authenticated by the running bundle.
    // Developer builds have no publisher pin and must never prompt for root.
    private static func checkedLauncher(_ operation: String) throws -> String {
        let failure = NSError(domain: "WindowsMacBridge.Setup", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "進階安裝、移除和復原需要已驗證發行者及 Apple 公證的完整正式版。開發版不會要求管理員密碼。"])
        guard distributionSupportsSetup, let resources = Bundle.main.resourceURL,
              let team = Bundle.main.object(forInfoDictionaryKey: "WMBPublisherTeamID") as? String,
              team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
              let digest = Bundle.main.object(forInfoDictionaryKey: "WMB\(operation)SHA256") as? String else { throw failure }
        let requirement = #"identifier "local.WindowsMacBridge" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\#(team)" and notarized"#
        var expected: SecRequirement?, code: SecStaticCode?, running: SecCode?
        guard SecRequirementCreateWithString(requirement as CFString, [], &expected) == errSecSuccess, let expected,
              SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], expected) == errSecSuccess,
              SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), expected) == errSecSuccess,
              let bytes = try? Data(contentsOf: resources.appendingPathComponent("LaunchEmbedded\(operation).sh")),
              bytes.count < 32 * 1024, SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest,
              let script = String(data: bytes, encoding: .utf8) else { throw failure }
        return script
    }

    private static var uninstallProcess: Process?
    static func uninstall(completion: @escaping @MainActor (Int32) -> Void) throws {
        guard uninstallProcess == nil, available else {
            throw NSError(domain: "WindowsMacBridge.Setup", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "移除已在進行，或此版本沒有完整背景元件。"])
        }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
        launcher.arguments = ["-c", try checkedLauncher("Uninstall"), "WindowsMacBridge-uninstall", Bundle.main.bundleURL.path]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice; launcher.standardError = FileHandle.nullDevice
        launcher.terminationHandler = { process in
            Task { @MainActor in
                uninstallProcess = nil; completion(process.terminationReason == .exit ? process.terminationStatus : -1)
            }
        }
        try launcher.run(); uninstallProcess = launcher
    }
    static func launch(recoverOnly: Bool = false) throws {
        guard available, uninstallProcess == nil else {
            throw NSError(domain: "WindowsMacBridge.Setup", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "這份 App 未包含背景元件；請使用完整單一 App 安裝版。"])
        }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
        launcher.arguments = ["-c", try checkedLauncher("Install"), "WindowsMacBridge-install", Bundle.main.bundleURL.path]
            + (recoverOnly ? ["--recover-only"] : [])
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
        // Close only our installed copy normally; the launcher waits for its
        // keyboard cleanup before replacing anything. Never force-quit it.
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "local.WindowsMacBridge")
            where app.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                app.bundleURL?.standardizedFileURL.path == "/Applications/WindowsMacBridge.app" {
            app.terminate()
        }
        // The independent launcher stages this bundle, waits for normal shutdown,
        // then asks macOS for administrator authentication and relaunches it.
        NSApp.terminate(nil)
    }
}
