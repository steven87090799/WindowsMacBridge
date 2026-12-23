import Foundation
import CoreGraphics
import ApplicationServices
import Carbon
import Darwin
import BridgeCore

public protocol ScreenshotCaptureJob: AnyObject, Sendable {
    func cancel(_ reason: ScreenshotFailure)
    func noteUserCancellation()
}
@MainActor public protocol ScreenshotCaptureDriving: AnyObject {
    func launch(to url: URL, kind: ScreenshotKind, processID: Int32,
                completion: @escaping @Sendable (Int32, ScreenshotFailure?) -> Void) throws -> any ScreenshotCaptureJob
}

@MainActor final class NativeScreenshotCaptureDriver: ScreenshotCaptureDriving {
    var focusedTarget: (@MainActor () -> FocusedWindowTarget?)?
    func launch(to url: URL, kind: ScreenshotKind, processID: Int32,
                completion: @escaping @Sendable (Int32, ScreenshotFailure?) -> Void) throws -> any ScreenshotCaptureJob {
        try launch(destination: url, kind: kind, processID: processID, completion: completion)
    }

    /// A private PNG completes without waiting for macOS floating-thumbnail storage.
    nonisolated static func arguments(kind: ScreenshotKind, destination: URL, windowID: NSNumber? = nil) throws -> [String] {
        var args = ["-x", "-t", "png"]
        if kind == .region { args += ["-i", "-s"] }
        if kind == .activeWindow {
            guard let windowID else { throw ScreenshotFailure.processFailure }
            args += ["-l", windowID.stringValue]
        }
        args.append(destination.path)
        return args
    }

    /// The first matching PID may be a different window of the same app.
    /// Require the front normal window of that app to uniquely match AX's
    /// focused frame. Do not use titles, private AX APIs or an extra scan.
    nonisolated static func activeWindowID(in windows: [[String: Any]], processID: Int32,
                                            focusedFrame: CGRect) -> NSNumber? {
        guard processID > 0, !focusedFrame.isEmpty, !focusedFrame.isInfinite else { return nil }
        var selected: NSNumber?
        for window in windows.prefix(128) {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0 > 0 else { continue }
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            let matches = abs(frame.minX - focusedFrame.minX) <= 1 && abs(frame.minY - focusedFrame.minY) <= 1 &&
                abs(frame.width - focusedFrame.width) <= 1 && abs(frame.height - focusedFrame.height) <= 1
            if !matches {
                if selected == nil { return nil }
                continue
            }
            guard selected == nil, let id = window[kCGWindowNumber as String] as? NSNumber,
                  id.int64Value > 0, id.int64Value <= Int64(UInt32.max) else { return nil }
            selected = id
        }
        return selected
    }

    nonisolated private static func focusedFrame(_ target: FocusedWindowTarget) -> CGRect? {
        guard target.work.isCurrent else { return nil }
        let application = AXUIElementCreateApplication(target.processID)
        AXUIElementSetMessagingTimeout(application, 0.05)
        guard let window = FocusedWindowTarget.read(from: application), CFEqual(window, target.window) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.05)
        func attribute(_ key: String) -> AXValue? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, key as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            return unsafeDowncast(value, to: AXValue.self)
        }
        var point = CGPoint.zero, size = CGSize.zero
        guard let position = attribute(kAXPositionAttribute), AXValueGetValue(position, .cgPoint, &point),
              let dimensions = attribute(kAXSizeAttribute), AXValueGetValue(dimensions, .cgSize, &size),
              size.width > 0, size.height > 0, target.work.isCurrent else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func launch(destination: URL, kind: ScreenshotKind, processID: Int32,
                        completion: @escaping @Sendable (Int32, ScreenshotFailure?) -> Void) throws -> any ScreenshotCaptureJob {
        let target = kind == .activeWindow ? focusedTarget?() : nil
        let job = NativeScreenshotJob(prepareArguments: {
            guard !IsSecureEventInputEnabled(), CGPreflightScreenCaptureAccess() else { throw ScreenshotFailure.permissionDenied }
            var windowID: NSNumber?
            if kind == .activeWindow {
                // Explicit capture metadata only; worker pool ends before the process starts.
                guard let target, target.processID == processID, let frame = Self.focusedFrame(target),
                      let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                               kCGNullWindowID) as? [[String: Any]],
                      let id = Self.activeWindowID(in: windows, processID: processID, focusedFrame: frame),
                      Self.focusedFrame(target) == frame else { throw ScreenshotFailure.policyCancelled }
                windowID = id
            }
            return try Self.arguments(kind: kind, destination: destination, windowID: windowID)
        }, completion: completion)
        job.start(); return job
    }
}

/// The manager's single-flight slot bounds this serial queue to one capture job.
final class NativeScreenshotJob: ScreenshotCaptureJob, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "WindowsMacBridge.screenshot-launch", qos: .userInitiated)
    private let process = Process()
    private let pipe = Pipe()
    private let lock = NSLock()
    private let diagnosticLock = NSLock()
    private var failure: ScreenshotFailure?
    /// Esc during region selection only explains a non-zero exit; it must not
    /// discard a capture that screencapture completed successfully.
    private var userCancellationNoted = false
    private var diagnostic = Data()
    private var terminationSent = false, startRequested = false
    private let prepareArguments: @Sendable () throws -> [String]
    private let completion: @Sendable (Int32, ScreenshotFailure?) -> Void
    init(executable: URL = URL(fileURLWithPath: "/usr/sbin/screencapture"),
         prepareArguments: @escaping @Sendable () throws -> [String],
         completion: @escaping @Sendable (Int32, ScreenshotFailure?) -> Void) {
        self.prepareArguments = prepareArguments; self.completion = completion
        process.executableURL = executable; process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { handle.readabilityHandler = nil; return }
            self.diagnosticLock.lock()
            let bytes = (try? handle.read(upToCount: 4096)) ?? Data()
            if bytes.isEmpty { handle.readabilityHandler = nil; self.diagnosticLock.unlock(); return }
            self.diagnostic.append(bytes.prefix(max(0, 4096 - self.diagnostic.count)))
            self.diagnosticLock.unlock()
        }
        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.pipe.fileHandleForReading.readabilityHandler = nil
            self.diagnosticLock.lock()
            // The child has exited, so its output is already buffered. Read it
            // without blocking: an inherited write end must never stall completion
            // and hold the single capture slot until relaunch.
            let descriptor = self.pipe.fileHandleForReading.fileDescriptor
            let flags = fcntl(descriptor, F_GETFL)
            if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
            let tail = (try? self.pipe.fileHandleForReading.read(upToCount: 4096)) ?? Data()
            self.diagnostic.append(tail.prefix(max(0, 4096 - self.diagnostic.count)))
            let diagnostic = String(decoding: self.diagnostic, as: UTF8.self).lowercased()
            self.diagnosticLock.unlock()
            self.lock.lock()
            var result = self.failure
            let escaped = self.userCancellationNoted
            self.lock.unlock()
            if result == nil && finished.terminationStatus != 0 {
                if diagnostic.contains("denied") || diagnostic.contains("not permitted") || diagnostic.contains("permission") { result = .permissionDenied }
                else if diagnostic.contains("no space") || diagnostic.contains("write") { result = .diskFailure }
                else if escaped || diagnostic.contains("canceled") || diagnostic.contains("user cancelled") || diagnostic.contains("no selection to capture. cancelling") { result = .userCancelled }
                else { result = .processFailure }
            }
            completion(finished.terminationStatus, result)
        }
    }
    private var cancellation: ScreenshotFailure? { lock.lock(); defer { lock.unlock() }; return failure }
    func start() {
        lock.lock()
        guard !startRequested else { lock.unlock(); return }
        startRequested = true; lock.unlock()
        Self.queue.async { [self] in
            autoreleasepool {
                if let reason = cancellation { completion(1, reason); return }
                do {
                    process.arguments = try prepareArguments()
                    if let reason = cancellation { completion(1, reason); return }
                    try process.run()
                    try? pipe.fileHandleForWriting.close()
                    if cancellation != nil { terminateIfRunning() }
                } catch {
                    pipe.fileHandleForReading.readabilityHandler = nil
                    try? pipe.fileHandleForWriting.close()
                    completion(1, cancellation ?? (error as? ScreenshotFailure) ?? .processFailure)
                }
            }
        }
    }
    func noteUserCancellation() {
        lock.lock(); userCancellationNoted = true; lock.unlock()
    }
    func cancel(_ reason: ScreenshotFailure) {
        lock.lock(); if failure == nil { failure = reason }; lock.unlock()
        terminateIfRunning()
    }
    private func terminateIfRunning() {
        guard process.isRunning else { return }
        lock.lock()
        guard !terminationSent else { lock.unlock(); return }
        terminationSent = true; lock.unlock()
        process.terminate()
        // One escalation for this still-running owned child; never a new capture job.
        // Keep responsibility for this process if the manager is released
        // between sending TERM and the bounded escalation.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            guard process.isRunning else { return }
            _ = kill(self.process.processIdentifier, SIGKILL)
        }
    }
}
