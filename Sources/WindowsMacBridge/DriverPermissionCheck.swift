import Foundation
import BridgeCore

enum DriverPermissionCheck {
    struct Result: Sendable { let granted: Bool; let registered: Bool }
    static func read() async -> Result? {
        let worker = Task.detached(priority: .utility) { () -> Result? in
            let process = Process()
            let output = Pipe()
            let reader = output.fileHandleForReading
            let fd = reader.fileDescriptor
            defer { try? reader.close() }
            guard !Task.isCancelled, fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return nil }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/systemextensionsctl")
            process.arguments = ["list"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            try? output.fileHandleForWriting.close()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(2)
            var eof = false
            while !Task.isCancelled && clock.now < deadline && data.count <= 16_384 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 { data.append(contentsOf: buffer.prefix(count)); continue }
                if count == 0 {
                    eof = true
                    if !process.isRunning { break }
                } else if errno != EAGAIN && errno != EINTR { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            if process.isRunning {
                process.terminate()
                let grace = clock.now + .milliseconds(150)
                while process.isRunning && clock.now < grace { usleep(10_000) }
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                // Foundation owns the child until exit. Never block a host task on waitUntilExit.
                let limit = clock.now + .milliseconds(200)
                while process.isRunning && clock.now < limit { usleep(10_000) }
                return nil
            }
            guard !Task.isCancelled, eof, process.terminationStatus == 0, data.count <= 16_384,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return Result(granted: DriverApproval.isEnabled(in: text), registered: DriverApproval.isRegistered(in: text))
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
