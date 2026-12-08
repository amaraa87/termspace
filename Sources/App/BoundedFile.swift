import Foundation

/// The most the app reads of a file of its own (settings, the saved layout) or of the user's ssh
/// config. Far above anything real; a file beyond it is not what its name says.
let largestOwnFile = 1 << 20

/// A file's bytes, or nil unless it is a plain file of at most `limit` bytes. It is opened
/// without waiting and sized from the open file, so a pipe or a device left under that name
/// cannot hold the caller up, and a file far bigger than anything real is never loaded.
/// `followLinks: false` also refuses a link (for folders other programs write into).
func boundedFile(at path: String, limit: Int, followLinks: Bool = true) -> Data? {
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | (followLinks ? 0 : O_NOFOLLOW))
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= off_t(limit) else { return nil }
    var data = Data(count: Int(info.st_size))
    var filled = 0
    // Until the whole file is in or it ends: one call may bring only a part, and a signal may
    // interrupt it before it brings anything.
    let failed = data.withUnsafeMutableBytes { buffer -> Bool in
        while filled < buffer.count, let base = buffer.baseAddress {
            let count = read(descriptor, base + filled, buffer.count - filled)
            if count > 0 { filled += count } else if count == 0 { break } else if errno != EINTR { return true }
        }
        return false
    }
    return failed ? nil : data.prefix(filled)
}

/// The same, as text.
func boundedText(at path: String, limit: Int) -> String? {
    boundedFile(at: path, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
}

/// Writes one of the app's own files so that after a crash, a kernel panic or a power cut it holds
/// the old bytes or the new ones, whole. `.atomic` only fsyncs before its rename, which may reach
/// the drive before the data does (`man 2 fsync`); F_FULLFSYNC flushes the drive first. The temp
/// file has a fixed name, so one left by a write that was killed is reused by the next one and
/// never piles up (one copy of the app writes at a time, see `InstanceLock`). On any failure the
/// old file stays as it was, the temp file is removed, and the POSIX error is thrown.
/// `flush` is the full flush; only the self-check passes one of its own, to fail it on purpose.
/// The settings and the arrangement are written on `fileWrites`.
func writeWhole(_ data: Data, to url: URL, flush: (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) }) throws {
    let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
    let fd = open(temp.path, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var failure: Int32 = 0
    // The file it replaces keeps its mode (`.atomic` did the same); a new one is 0644.
    var old = stat()
    if stat(url.path, &old) == 0, fchmod(fd, old.st_mode & 0o7777) != 0 { failure = errno }
    data.withUnsafeBytes { buffer in
        var done = 0
        while done < buffer.count, let base = buffer.baseAddress {
            let n = write(fd, base + done, buffer.count - done)
            if n > 0 { done += n } else if n < 0 && errno == EINTR { continue } else { failure = n < 0 ? errno : EIO; return }
        }
    }
    // Some volumes (network shares) refuse F_FULLFSYNC: fsync is then the best there is. Any
    // other failure is the drive's own, and fsync could not make up for it: the file stays.
    if failure == 0, flush(fd) != 0 {
        let code = errno
        failure = !fullFlushUnsupported(code) ? code : fsync(fd) != 0 ? errno : 0
    }
    if close(fd) != 0, failure == 0 { failure = errno }
    if failure == 0, rename(temp.path, url.path) != 0 { failure = errno }
    if failure != 0 { unlink(temp.path); throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
}

/// Where the settings and the arrangement are written, one at a time and in order (`writeWhole`'s
/// temp name is fixed). A full flush can take tens of milliseconds, so a save made by a timer
/// does not wait for it on the main thread; one made directly (quit, power-off, the self-test)
/// waits with `fileWrites.sync {}` for every write queued before it.
let fileWrites = DispatchQueue(label: "Termspace.fileWrites")

/// F_FULLFSYNC failed because the volume does not do it, not because the drive failed.
func fullFlushUnsupported(_ code: Int32) -> Bool { [ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL].contains(code) }
