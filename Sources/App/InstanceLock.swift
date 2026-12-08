import Foundation

/// One normal copy of the app at a time. Each copy keeps the whole saved layout and the whole
/// settings in memory and writes them out in full, so two of them would save over each other and
/// the last one to quit would decide what comes back.
enum InstanceLock {
    /// Tries to take the lock in `folder`. `held` is the open lock, or nil when it was not taken;
    /// keep it open, the system lets go of it when the process ends, also after a crash.
    /// `holder` is set when another copy has the lock: its process id (0 if it left none to read).
    static func take(in folder: URL) -> (held: Int32?, holder: pid_t?) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // O_CLOEXEC: a shell that inherited the descriptor would keep the lock after the app quit.
        let descriptor = open(folder.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        // No lock file (the folder can't be written, or the file can't be opened): starting is
        // better than refusing, at the price of no guard in that state.
        guard descriptor >= 0 else { return (nil, nil) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            // Only "someone has it" means another copy runs. Any other refusal (a volume that
            // knows no such locks) must not keep the app from ever starting.
            let taken = errno == EWOULDBLOCK
            var text = [CChar](repeating: 0, count: 16)
            pread(descriptor, &text, 15, 0)
            close(descriptor)
            return (nil, taken ? pid_t(atoi(text)) : nil)
        }
        ftruncate(descriptor, 0)
        _ = "\(getpid())".withCString { pwrite(descriptor, $0, strlen($0), 0) }
        return (descriptor, nil)
    }
}
