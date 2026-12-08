import Foundation

// The Git panel's data: the branch, its upstream, the changed files and their diffs, for the
// folder of the focused tab. Unlike `GitInfo` (which reads only git's files for a branch name),
// this runs `git` itself, so it runs only while the Git panel is open and only for local folders,
// or when the user asks New Task or Remove Task for a worktree (`NewTask`, the only git writes;
// that checkout runs the repository's own filters, so its files come out as they should).
// Git runs with the repository's own programs switched off (fsmonitor, hooks, external diff,
// textconv, and the clean/process filters the repository's own config defines), reads file names
// literally (not as patterns), takes no optional locks (it never rewrites the index), gets no
// terminal or password prompt, and is stopped after 5 seconds.
// Filters from the user's or the system's config (LFS after `git lfs install`) still run, as in
// any `git status`: switched off, a file they filter can show as changed when it is not.
// ponytail: so a repo-local filter's files can show as changed (`git lfs install --local`).

struct GitFile: Identifiable, Equatable, Sendable {
    enum Area: String, Sendable { case staged, unstaged, untracked, conflicted }
    var id: String { "\(area.rawValue):\(path)" }
    var path: String
    /// Where a renamed or copied file came from.
    var originalPath: String?
    var area: Area
    /// Git's letter: M modified, A added, D deleted, R renamed, C copied, T type changed, U conflict, ? new.
    var code: Character
    /// nil = binary, or not counted (new files).
    var added: Int?
    var removed: Int?
}

struct GitStatus: Equatable, Sendable {
    /// The repository's top folder.
    var root: String
    /// nil = no branch checked out.
    var branch: String?
    var commit: String?
    var upstream: String?
    var ahead = 0, behind = 0
    var lastSubject: String?
    var lastAge: String?
    var files: [GitFile] = []
    /// How many entries were read; `files` holds at most `GitChanges.shownFiles` of them.
    var totalFiles = 0
    /// Git listed more than its output limit held: there are more entries than `totalFiles`.
    var listCut = false
    /// Counting lines took longer than the limit here: the files have no counts, and the count
    /// runs are skipped for this folder until asked again (the list itself stays live, see `GitMonitor`).
    var countsSlow = false
    /// The repository a linked worktree belongs to (its main checkout's name); nil for a main checkout.
    var mainRepository: String?
}

enum GitChanges {
    /// A git that does not ask to install anything: /usr/bin/git is a stub that opens the
    /// developer tools installer on a Mac without them.
    static let executable: String? = [
        "/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    static let safety = ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                         "-c", "core.quotePath=false", "-c", "color.ui=false", "--literal-pathspecs",
                         // No transport (any git version): protocols off by default and each built-in one by
                         // name (a user's or repository's protocol.<name>.allow beats the default); in run(),
                         // GIT_ALLOW_PROTOCOL="" too, which overrides all of these for every protocol.
                         "-c", "protocol.allow=never"] + ["file", "git", "ssh", "http", "https", "ftp", "ftps", "ext"].flatMap { ["-c", "protocol.\($0).allow=never"] }

    /// Variables no git run here inherits: they would point git at another repository, index or program.
    static let removedVariables = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_EXTERNAL_DIFF", "GIT_PAGER", "PAGER"]
    static let setVariables: [(String, String)] = [
        ("GIT_TERMINAL_PROMPT", "0"),
        // A partial clone fetches missing objects on demand, through the repository's own
        // transport settings (core.sshCommand, uploadpack): never from here; such a count or diff fails instead.
        ("GIT_NO_LAZY_FETCH", "1"),
        ("GIT_ALLOW_PROTOCOL", ""), // allows no protocol, remote helpers included, whatever the config says
        // Only New Task's checkout smudges: Git LFS files arrive as pointers, nothing is downloaded.
        ("GIT_LFS_SKIP_SMUDGE", "1"),
        ("GIT_OPTIONAL_LOCKS", "0"),
        ("LC_ALL", "C"),
    ]

    /// Runs git in `directory`. nil when it could not start. Past `timeout` it is killed and says so.
    /// Output past `limit` bytes is read and dropped, so git never waits on a full pipe.
    /// `config` is set through git's environment (any key, even one holding "=").
    /// `errors`: git's error output joins the output (one pipe, so neither can fill up), for a
    /// refusal to be shown in git's own words.
    static func run(_ arguments: [String], in directory: String, config: [(String, String)] = [], timeout: TimeInterval = 5, limit: Int = 4 << 20, errors: Bool = false) -> (status: Int32, output: Data, timedOut: Bool, truncated: Bool)? {
        guard let git = executable else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = safety + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        for key in removedVariables { environment.removeValue(forKey: key) }
        for (key, value) in setVariables { environment[key] = value }
        // Opened from Finder the app's PATH is the bare system one; a filter from the user's own
        // config (git-lfs, set up with `git lfs install`) lives beside Homebrew's git.
        environment["PATH"] = [(git as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        environment["GIT_CONFIG_COUNT"] = String(config.count)
        for (i, (key, value)) in config.enumerated() { environment["GIT_CONFIG_KEY_\(i)"] = key; environment["GIT_CONFIG_VALUE_\(i)"] = value }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errors ? pipe : FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // The whole process group: Process starts git as the leader of its own group, and a filter
        // or helper git started holds the pipe open, so killing git alone left the read below waiting.
        // shortcut: a child that leaves the group (setsid) still holds the pipe; read with a deadline if one ever does.
        let stop = DispatchWorkItem { if process.isRunning { kill(-process.processIdentifier, SIGKILL) } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: stop)
        var output = Data(), truncated = false
        let reader = pipe.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            if output.count + chunk.count > limit { truncated = true }
            if output.count < limit { output.append(chunk.prefix(limit - output.count)) }
        }
        process.waitUntilExit()
        stop.cancel()
        // Killed by the timer (git itself never dies of a signal here), not judged by the clock: a Mac
        // that slept during the run, or a run that finished just in time, is not a timeout.
        return (process.terminationStatus, output, process.terminationReason == .uncaughtSignal, truncated)
    }

    /// At most this many changed files are kept (an untracked folder missing from .gitignore can list thousands).
    static let shownFiles = 500

    /// Output cut at the size limit ends inside a record: everything after the last NUL goes.
    static func wholeRecords(_ data: Data) -> Data {
        guard let last = data.lastIndex(of: 0) else { return Data() }
        return data[..<data.index(after: last)]
    }

    /// The files the panel lists: conflicts, then staged, unstaged and new ones, at most `shownFiles`.
    static func capped(_ status: GitStatus) -> GitStatus {
        var status = status
        let order: [GitFile.Area: Int] = [.conflicted: 0, .staged: 1, .unstaged: 2, .untracked: 3]
        status.totalFiles = status.files.count
        status.files = Array(status.files.enumerated().sorted { (order[$0.element.area] ?? 4, $0.offset) < (order[$1.element.area] ?? 4, $1.offset) }
            .prefix(shownFiles).map(\.element))
        return status
    }

    /// The filter drivers the repository's own config (scope local or worktree) has a key for, from
    /// `git config --show-scope -z --name-only --get-regexp ^filter\.`: scope, name, scope, name…
    static func filterDrivers(_ data: Data) -> Set<String> {
        let records = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        return Set(stride(from: 0, to: records.count - 1, by: 2).compactMap { i in
            let scope = records[i], name = records[i + 1]
            guard scope == "local" || scope == "worktree", name.hasPrefix("filter."), let dot = name.lastIndex(of: "."),
                  dot > name.index(name.startIndex, offsetBy: 6) else { return nil }
            return String(name[name.index(name.startIndex, offsetBy: 7)..<dot])
        })
    }

    enum FiltersOff { case keys([(String, String)]), timedOut, failed }

    /// Every filter the repository's own config defines, switched off (an empty command is no
    /// filter to git; `required` off so a skipped one is not an error).
    static func filtersOff(in root: String, timeout: TimeInterval = 5) -> FiltersOff {
        guard let listed = run(["config", "--show-scope", "-z", "--name-only", "--get-regexp", "^filter\\."], in: root, timeout: timeout) else { return .failed }
        if listed.timedOut { return .timedOut }
        guard !listed.truncated, listed.status == 0 || listed.status == 1 else { return .failed }
        return .keys(filterDrivers(listed.output).sorted().flatMap { [("filter.\($0).clean", ""), ("filter.\($0).process", ""), ("filter.\($0).required", "false")] })
    }

    /// Submodules are compared by the commit they point at, never looked inside: git in a
    /// submodule reads that submodule's own config, whose filters and diff programs nothing here
    /// switches off. (A diff also gets `--submodule=short`, so `diff.submodule` cannot start one.)
    static let submodules = "--ignore-submodules=dirty"

    /// `git rev-parse --show-toplevel`: the path and git's newline, nothing else trimmed (a folder may end in a space).
    static func topLevel(_ data: Data) -> String? {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        return text.isEmpty ? nil : text
    }

    /// What a look at a folder found.
    enum Look: Equatable, Sendable {
        case repository(GitStatus)
        case notRepository
        /// Git ran past its time (a very large repository): not tried again for that folder until asked.
        case timedOut
        /// No git could run (none installed, or it failed).
        case failed
    }

    /// The repository `directory` is in, as it is now. `counts` false = no line counts (too slow there).
    static func look(at directory: String, timeout: TimeInterval = 5, counts wanted: Bool = true) -> Look {
        guard let top = run(["rev-parse", "--show-toplevel"], in: directory, timeout: timeout) else { return .failed }
        if top.timedOut { return .timedOut }
        guard top.status == 0, let root = topLevel(top.output) else { return .notRepository }
        let off: [(String, String)]
        switch filtersOff(in: root, timeout: timeout) {
        case .keys(let keys): off = keys
        case .timedOut: return .timedOut
        case .failed: return .failed
        }
        // Every new file listed by itself (not a new folder as one entry), so each has a diff.
        guard let porcelain = run(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", submodules], in: root, config: off, timeout: timeout) else { return .failed }
        if porcelain.timedOut { return .timedOut }
        guard porcelain.status == 0 else { return .failed }
        var status = capped(parse(porcelain: porcelain.truncated ? wholeRecords(porcelain.output) : porcelain.output, root: root))
        status.listCut = porcelain.truncated
        status.mainRepository = GitInfo.mainRepository(of: root)
        // Counts from a run that was killed, failed or cut short would be partial: none rather than wrong ones.
        status.countsSlow = !wanted
        func counts(_ arguments: [String]) -> [String: (added: Int?, removed: Int?)] {
            guard wanted, let result = run(arguments, in: root, config: off, timeout: timeout) else { return [:] }
            if result.timedOut { status.countsSlow = true }
            guard !result.timedOut, !result.truncated, result.status == 0 else { return [:] }
            return parse(numstat: result.output)
        }
        let unstaged = counts(["diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", submodules])
        let staged = counts(["diff", "--cached", "--numstat", "-z", "-M", "--no-ext-diff", "--no-textconv", submodules])
        for i in status.files.indices {
            let counts = status.files[i].area == .staged ? staged[status.files[i].path] : status.files[i].area == .untracked ? nil : unstaged[status.files[i].path]
            status.files[i].added = counts?.added
            status.files[i].removed = counts?.removed
        }
        // No signature check: that would run the gpg program the repository's config names.
        if status.commit != nil, let log = run(["log", "-1", "--no-show-signature", "--format=%s%x00%cr"], in: root, config: off, timeout: timeout), !log.timedOut, log.status == 0,
           let text = String(data: log.output, encoding: .utf8) {
            let parts = text.trimmingCharacters(in: .newlines).components(separatedBy: "\0")
            status.lastSubject = parts.first.flatMap { $0.isEmpty ? nil : $0 }
            status.lastAge = parts.count > 1 ? parts[1] : nil
        }
        return .repository(status)
    }

    /// The diff of one changed file, as git prints it (a note at the end when it was cut short). nil = git failed.
    static func diff(_ file: GitFile, root: String) -> String? {
        // A new folder listed as one entry is a repository of its own: nothing to diff here.
        if file.area == .untracked, file.path.hasSuffix("/") { return "A new folder that is a git repository of its own; its files are not listed here." }
        let common = ["--no-ext-diff", "--no-textconv", "--no-color"]
        let arguments: [String] = switch file.area {
        case .staged: ["diff", "--cached", "-M", submodules, "--submodule=short"] + common + ["--", file.path] + (file.originalPath.map { [$0] } ?? [])
        case .unstaged, .conflicted: ["diff", submodules, "--submodule=short"] + common + ["--", file.path]
        // A new file against nothing; git says "different" with status 1.
        case .untracked: ["diff", "--no-index"] + common + ["--", "/dev/null", file.path]
        }
        guard case .keys(let off) = filtersOff(in: root), let result = run(arguments, in: root, config: off, limit: 2 << 20),
              !result.timedOut, result.status == 0 || result.status == 1 else { return nil }
        let text = String(decoding: result.output, as: UTF8.self)
        return result.truncated ? text + "\n\\ The diff is longer than 2 MB; the rest is not shown.\n" : text
    }

    /// How each line of a diff is drawn. "---" and "+++" are file headers only before the first
    /// hunk; inside one, "----" is a removed "---" line and "+++i;" an added "++i;".
    enum LineKind: Sendable { case header, hunk, added, removed, context }
    static func lineKinds(_ lines: [Substring]) -> [LineKind] {
        var inHunk = false
        return lines.map { line in
            if line.hasPrefix("diff ") { inHunk = false; return .header }
            if line.hasPrefix("@@") { inHunk = true; return .hunk }
            if !inHunk { return .header }
            if line.hasPrefix("+") { return .added }
            if line.hasPrefix("-") { return .removed }
            return .context
        }
    }

    /// `git status --porcelain=v2 --branch -z`: header lines, then one record per file. A file
    /// changed both in the index and in the work tree is listed twice, once per area.
    static func parse(porcelain data: Data, root: String) -> GitStatus {
        var status = GitStatus(root: root)
        let records = data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        func add(_ code: Character, _ path: String, _ area: GitFile.Area, from: String? = nil) {
            status.files.append(GitFile(path: path, originalPath: from, area: area, code: code))
        }
        while i < records.count {
            let record = records[i]
            i += 1
            if record.hasPrefix("# ") {
                let parts = record.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "branch.oid": status.commit = parts[1] == "(initial)" ? nil : String(parts[1].prefix(7))
                case "branch.head": status.branch = parts[1] == "(detached)" ? nil : parts[1]
                case "branch.upstream": status.upstream = parts[1]
                case "branch.ab":
                    let ab = parts[1].split(separator: " ")
                    if ab.count == 2 { status.ahead = Int(ab[0].dropFirst()) ?? 0; status.behind = Int(ab[1].dropFirst()) ?? 0 }
                default: break
                }
                continue
            }
            guard let kind = record.first else { continue }
            switch kind {
            case "1", "2":
                // "1 XY sub mH mI mW hH hI path"; "2" has one more field (the score) and is
                // followed by a record holding the path it came from.
                let fields = record.split(separator: " ", maxSplits: kind == "1" ? 8 : 9, omittingEmptySubsequences: false).map(String.init)
                guard fields.count == (kind == "1" ? 9 : 10), fields[1].count == 2 else { continue }
                let path = fields[fields.count - 1]
                var from: String?
                if kind == "2", i < records.count { from = records[i]; i += 1 }
                let x = fields[1].first!, y = fields[1].last!
                if x != "." { add(x, path, .staged, from: from) }
                if y != "." { add(y, path, .unstaged) }
            case "u":
                let fields = record.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false).map(String.init)
                if fields.count == 11 { add("U", fields[10], .conflicted) }
            case "?":
                add("?", String(record.dropFirst(2)), .untracked)
            default: break
            }
        }
        return status
    }

    /// `git diff --numstat -z`: "added<TAB>removed<TAB>path" per file; a rename leaves the path
    /// empty and follows with two records, from and to. "-" counts = binary (nil).
    static func parse(numstat data: Data) -> [String: (added: Int?, removed: Int?)] {
        var counts: [String: (added: Int?, removed: Int?)] = [:]
        let records = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        while i < records.count {
            let parts = records[i].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            i += 1
            guard parts.count == 3 else { continue }
            var path = parts[2]
            if path.isEmpty, i + 1 < records.count { path = records[i + 1]; i += 2 }
            counts[path] = (Int(parts[0]), Int(parts[1]))
        }
        return counts
    }
}

extension GitChanges {
    /// Parses git's own output for every kind of record (rename, conflict, new file, spaces in
    /// names, binary counts). Runs no git (`SelfTest.runGitPanel` runs the real thing). Empty = all good.
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        let porcelain = ["# branch.oid 0123456789abcdef0123456789abcdef01234567", "# branch.head feature/x", "# branch.upstream origin/feature/x",
                         "# branch.ab +2 -1", "1 .M N... 100644 100644 100644 aaaa bbbb src/a b.swift", "1 AM N... 000000 100644 100644 0000 cccc new.txt",
                         "2 R. N... 100644 100644 100644 dddd eeee R100 docs/new name.md", "docs/old.md",
                         "u UU N... 100644 100644 100644 100644 f1 f2 f3 conflict.txt", "? untracked file.txt"].joined(separator: "\0") + "\0"
        let s = parse(porcelain: Data(porcelain.utf8), root: "/r")
        expect(s.branch == "feature/x" && s.commit == "0123456" && s.upstream == "origin/feature/x" && s.ahead == 2 && s.behind == 1,
               "the branch header: \(String(describing: s.branch)) \(String(describing: s.commit)) \(s.ahead)/\(s.behind)")
        let files = s.files.map { "\($0.area.rawValue) \($0.code) \($0.path)" + ($0.originalPath.map { " <- \($0)" } ?? "") }
        expect(files == ["unstaged M src/a b.swift", "staged A new.txt", "unstaged M new.txt", "staged R docs/new name.md <- docs/old.md",
                         "conflicted U conflict.txt", "untracked ? untracked file.txt"], "the files, once per area: \(files)")
        let fresh = parse(porcelain: Data("# branch.oid (initial)\0# branch.head (detached)\0".utf8), root: "/r")
        expect(fresh.branch == nil && fresh.commit == nil && fresh.files.isEmpty, "no commit yet and no branch")
        let counts = parse(numstat: Data("3\t1\tsrc/a b.swift\0-\t-\timage.png\00\t0\t\0docs/old.md\0docs/new name.md\0".utf8))
        let kinds = lineKinds(["diff --git a/x b/x", "--- a/x", "+++ b/x", "@@ -1,2 +1,2 @@", "----", "+++i;", " same", "diff --git a/y b/y", "--- a/y"])
        expect(kinds == [.header, .header, .header, .hunk, .removed, .added, .context, .header, .header], "diff lines: \(kinds)")
        let many = GitStatus(root: "/r", files: (0..<(shownFiles + 100)).map { GitFile(path: "n\($0)", area: .untracked, code: "?") }
                                             + [GitFile(path: "s", area: .staged, code: "M")])
        let kept = capped(many)
        expect(kept.files.count == shownFiles && kept.totalFiles == shownFiles + 101 && kept.files.first?.path == "s",
               "a huge list is capped, staged files first, the real total kept")
        expect(wholeRecords(Data("? a\u{0}? b\u{0}? par".utf8)) == Data("? a\u{0}? b\u{0}".utf8) && wholeRecords(Data("? par".utf8)).isEmpty,
               "output cut at the limit loses only its broken last record")
        let scoped = ["global", "filter.lfs.process", "local", "filter.mark.clean", "worktree", "filter.a.b.required", "local", "filter.x", "system", "filter.s.clean", ""]
        expect(filterDrivers(Data(scoped.joined(separator: "\u{0}").utf8)) == ["mark", "a.b"],
               "the filter drivers the repository's own config defines, dotted names whole; the user's own (LFS) left alone")
        expect(topLevel(Data("/tmp/project \n".utf8)) == "/tmp/project " && topLevel(Data("\n".utf8)) == nil, "the repository path keeps its own spaces")
        expect(counts.count == 3 && counts["src/a b.swift"]?.added == 3 && counts["src/a b.swift"]?.removed == 1
               && counts["image.png"]?.added == nil && counts["docs/new name.md"]?.added == 0, "numstat with a binary file and a rename: \(counts.keys.sorted())")
        return failed
    }
}

/// Keeps the newest look at the focused tab's repository, read on a background queue.
@MainActor
final class GitMonitor {
    /// The newest look (nil = none finished yet for `directory`).
    private(set) var look: GitChanges.Look?
    var status: GitStatus? { if case .repository(let status) = look { status } else { nil } }
    /// The folder the newest look was for.
    private(set) var directory: String?
    /// Called after every finished look, changed or not (an open diff may have changed anyway).
    var onChange: (() -> Void)?
    /// Folders where `git status` ran past its time: not looked at again until `retry`.
    private var timedOut: Set<String> = []
    /// Folders where counting lines ran past its time: listed as usual, without counts, until `retry`.
    private var noCounts: Set<String> = []
    private let queue = DispatchQueue(label: "com.amaraa87.termspace.git", qos: .utility)
    private var reading = false
    private var askedAgain: String??
    /// Moves on with every `retry`: a look that started before one does not mark its folder slow again.
    private var generation = 0

    /// Looks at the repository of `directory` (nil = none: the panel shows nothing). One look at a
    /// time; a request during it is served after it, with the newest folder.
    func refresh(directory: String?) {
        if reading { askedAgain = .some(directory); return }
        if let directory, timedOut.contains(directory) {
            if self.directory != directory || look != .timedOut { self.directory = directory; look = .timedOut; onChange?() }
            return
        }
        reading = true
        let counts = !(directory.map(noCounts.contains) ?? false), started = generation
        queue.async {
            // No local folder (a remote tab, no tab): nothing to read, and that is an answer, not "reading".
            let found = directory.map { GitChanges.look(at: $0, counts: counts) } ?? .notRepository
            Task { @MainActor [weak self] in self?.finish(found, directory, counted: counts, generation: started) }
        }
    }

    /// The user asked again (opened the panel): a folder that timed out gets another try.
    func retry() { timedOut.removeAll(); noCounts.removeAll(); generation += 1 }

    private func finish(_ found: GitChanges.Look, _ folder: String?, counted: Bool, generation started: Int) {
        reading = false
        // Only a look that tried and ran out of time marks its folder, and only if no retry came since.
        if let folder, started == generation {
            if found == .timedOut { timedOut.insert(folder) }
            if counted, case .repository(let status) = found, status.countsSlow { noCounts.insert(folder) }
        }
        look = found
        directory = folder
        onChange?()
        if let again = askedAgain {
            askedAgain = nil
            refresh(directory: again)
        }
    }

    /// The diff of one file, handed to `done` on the main thread.
    func diff(_ file: GitFile, root: String, done: @escaping @MainActor (String?) -> Void) {
        queue.async {
            let text = GitChanges.diff(file, root: root)
            Task { @MainActor in done(text) }
        }
    }
}
