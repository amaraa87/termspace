import Foundation

/// The folder where Claude Code's status line, in each terminal, leaves the document it was
/// handed, named after the tab ("<tab id>.json"; see Integrations/claude-code/statusline.sh).
/// This watches the folder and keeps the latest status per tab. Nothing is polled: the system
/// reports a change to the folder, and the folder is read again.
@MainActor
final class StatusFolder {
    let url: URL
    private(set) var statuses: [UUID: ClaudeStatus] = [:]
    /// A tab's status appeared, changed or went away.
    var onChange: ((UUID) -> Void)?
    private var source: DispatchSourceFileSystemObject?
    /// A status document is a few hundred bytes. Anything much larger is not one, and is not read.
    static let largestDocument = 64 * 1024

    /// `base` holds one folder per running copy of the app, named after its process id: a second
    /// copy (started while the first still runs) must not empty the folder the first one is
    /// watching. Folders of copies that are gone are removed here; tab ids are new each launch,
    /// so what they hold belongs to nobody.
    init(base: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            if let pid = pid_t(name), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH {
                try? fm.removeItem(at: base.appendingPathComponent(name))
            }
        }
        url = base.appendingPathComponent("\(getpid())")
        try? fm.removeItem(at: url)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        watch()
    }

    /// Starts watching the folder, making it first if it is not there.
    private func watch() {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return } // no folder, no status: the bar just stays empty
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let source else { return }
                // The folder itself was deleted or moved (by hand, by a cleaner): the watch is on
                // something that is gone, so start over on a new folder.
                if !source.data.isDisjoint(with: [.delete, .rename]) {
                    source.cancel()
                    self.watch()
                }
                self.reload()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    /// Reads the folder again. (The system says that something in it changed, not what.)
    func reload() {
        var found: [UUID: ClaudeStatus] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(5))),
                  let data = Self.document(at: url.appendingPathComponent(name).path), let status = ClaudeStatus.parse(data) else { continue }
            found[id] = status
        }
        let changed = Set(found.keys).union(statuses.keys).filter { found[$0] != statuses[$0] }
        statuses = found
        changed.forEach { onChange?($0) }
    }

    /// A status document's bytes, or nil for anything that is not a plain file of a sane size.
    /// Opened without following a link and without waiting, and sized from the open file: a pipe
    /// or a link left under such a name must not hold up the main thread or lead elsewhere.
    static func document(at path: String) -> Data? { boundedFile(at: path, limit: largestDocument, followLinks: false) }

    /// At quit: this copy's folder goes.
    func remove() {
        source?.cancel()
        source = nil
        try? FileManager.default.removeItem(at: url)
    }

    /// A closed tab's document goes with it.
    func forget(_ tab: UUID) {
        // The document, and any half-written one a stopped run left (`<id>.json.<pid>.tmp`).
        let prefix = "\(tab.uuidString).json"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: url.appendingPathComponent(name))
        }
        if statuses.removeValue(forKey: tab) != nil { onChange?(tab) }
    }
}
