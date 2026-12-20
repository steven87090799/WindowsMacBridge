import Foundation
import Darwin
import BridgeCore

/// Never derive cleanup permission from a pathname or its age. A new file at
/// the same URL, a link, a directory or edited contents do not belong to us.
struct ScreenshotFileIdentity: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds, birthNanoseconds, modificationSeconds, modificationNanoseconds: Int
    private let size: off_t

    init?(_ url: URL) {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0 else { return nil }
        self.init(info: info)
    }
    private init?(info: stat) {
        guard info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        device = info.st_dev; inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec; birthNanoseconds = info.st_birthtimespec.tv_nsec
        modificationSeconds = info.st_mtimespec.tv_sec; modificationNanoseconds = info.st_mtimespec.tv_nsec
        size = info.st_size
    }

    /// Validate and read the same opened file. Recheck its identity and the
    /// visible path before allowing the snapshot to be displayed or copied.
    func read(at url: URL) -> Result<Data, ScreenshotFailure> {
        guard url.isFileURL, !Task.isCancelled else { return .failure(.policyCancelled) }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return .failure(.diskFailure) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, self == Self(info: info) else { return .failure(.diskFailure) }
        let result = BoundedImageFile.read(descriptor: fd)
        guard fstat(fd, &info) == 0, self == Self(info: info), self == Self(url) else { return .failure(.diskFailure) }
        return result
    }

    func discard(at url: URL) {
        guard self == Self(url) else { return }
        _ = unlink(url.path)
    }

    /// Only the private staging directory is swept after a crash. A copied
    /// attribute cannot grant ownership of a different file or a later edit.
    private static let attribute = "local.WindowsMacBridge.Capture"
    private var receipt: [UInt8] {
        Array("\(device):\(inode):\(birthSeconds):\(birthNanoseconds):\(modificationSeconds):\(modificationNanoseconds):\(size)".utf8)
    }
    func markTemporary(at url: URL) {
        guard self == Self(url) else { return }
        _ = receipt.withUnsafeBytes {
            setxattr(url.path, Self.attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW | XATTR_CREATE)
        }
    }
    private func hasReceipt(at url: URL) -> Bool {
        let expected = receipt
        var bytes = [UInt8](repeating: 0, count: expected.count)
        let count = bytes.withUnsafeMutableBytes {
            getxattr(url.path, Self.attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        return count == expected.count && bytes == expected
    }
    func discardAbandoned(at url: URL) {
        if hasReceipt(at: url) { discard(at: url) }
    }

    /// Publish on the same volume without any window in which the final name
    /// points to a partial PNG. Cross-volume destinations fail without copying.
    func publish(from stage: URL, to destination: URL) -> Bool {
        guard self == Self(stage) else { return false }
        // Do not publish the private cleanup receipt on the user's Desktop.
        let marked = hasReceipt(at: stage)
        if marked && removexattr(stage.path, Self.attribute, XATTR_NOFOLLOW) != 0 { return false }
        guard self == Self(stage) else { return false }
        if renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        if marked { markTemporary(at: stage) }
        return false
    }
}
