import Foundation
import Darwin

/// Installs a private file without exposing its contents before the rename.
package func writePrivateFile(_ data: Data, to url: URL) throws {
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
    func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw failure() }
    var needsClose = true
    defer {
        if needsClose { close(fd) }
        unlink(temporary.path)
    }
    guard fchmod(fd, 0o600) == 0 else { throw failure() }
    try data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let count = write(fd, base.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            if count == 0 { throw POSIXError(.EIO) }
            guard count > 0 else { throw failure() }
            offset += count
        }
    }
    while fsync(fd) != 0 {
        guard errno == EINTR else { throw failure() }
    }
    needsClose = false
    guard close(fd) == 0 else { throw failure() }
    guard rename(temporary.path, url.path) == 0 else { throw failure() }
}
