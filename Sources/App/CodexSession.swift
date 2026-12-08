import Foundation
import Darwin

// What the side panels can know about a Codex CLI session running in a tab.
//
// Found exactly, with no setup: Codex keeps its session file ("rollout",
// `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl`) open for writing for as long
// as the session runs, so the session file the tab's own process writes is the tab's session. It is
// never picked by folder, by the newest file or by title. Read-only: nothing under a Codex folder is
// ever written, and only the session file and `session_index.jsonl` are read (never auth.json, the
// history or the databases). That file is Codex's internal format, not a documented one: every
// field is optional, unknown rows are skipped, and when the format changes the panels show less,
// never made-up numbers.

/// A Codex found running in a tab.
struct CodexSessionRef: Equatable, Sendable {
    var pid: pid_t
    var started: Date?
    /// nil: Codex runs but has no session file yet (it makes it with the first message), or it
    /// writes several and none can be told to be the tab's own (`ambiguous`), or the one it writes
    /// turned out to be a subagent thread's (`withheld`) or cannot be told to be anyone's (`unreadable`).
    var rollout: URL?
    var ambiguous = false
    /// The file it writes turned out, once read, to be a subagent thread's: its figures are not shown.
    var withheld = false
    /// The file it writes starts with a row longer than any line read (over 8 MB), or its first row
    /// read is not its description, so whose thread it is cannot be told: its figures are not shown.
    var unreadable = false
    /// A Claude Code runs in the same job: it runs its Codex plugin's codex as its own child, so
    /// this Codex may be Claude Code's, not the tab's.
    var besideClaude = false
}

/// Token counts in Codex's own categories. Input includes the cached part, and total is input plus
/// output, so these never go through `TokenUsage`, which would count the cached part twice.
struct CodexTokens: Equatable, Sendable {
    var input = 0, cachedInput = 0, output = 0, reasoningOutput = 0, total = 0
    /// What Codex itself prints as "tokens used": the input not read from the cache, plus the output.
    var blended: Int { saturating(max(input - cachedInput, 0), output) }
}

extension CodexTokens {
    /// nil unless the row gives the input and the output: Codex left figures out, which is not zero,
    /// and a total alone has no parts to show (the inspector lists input and output under it).
    init?(_ doc: [String: Any]) {
        guard number(doc["input_tokens"]) != nil, number(doc["output_tokens"]) != nil else { return nil }
        self.init(input: tokenCount(doc["input_tokens"]), cachedInput: tokenCount(doc["cached_input_tokens"]),
                  output: tokenCount(doc["output_tokens"]), reasoningOutput: tokenCount(doc["reasoning_output_tokens"]))
        // Codex's own definition, where a row leaves the total out (or writes null).
        total = number(doc["total_tokens"]) == nil ? saturating(input, output) : tokenCount(doc["total_tokens"])
    }
}

/// One of the plan's usage windows, as Codex's newest request reported it.
struct CodexWindow: Equatable, Sendable {
    /// How long the window is ("rolling window duration, in minutes"); nil when Codex does not say.
    var minutes: Int?
    var usedPercent: Double
    var resetsAt: Date?
    /// Which of the two Codex reports ("primary", "secondary"): it names a window whose length is not said.
    var slot: String?
}

/// Everything read from a session file. Built a row at a time by `CodexSummaryBuilder`.
struct CodexSummary: Equatable, Sendable {
    var sessionID: String?
    var cwd: String?
    /// The Codex version that wrote the file.
    var version: String?
    var isSubagent = false
    var model: String?
    var effort: String?
    /// A turn has started and has not completed or been stopped.
    var busy = false
    /// When that turn started (its row's time, ISO 8601). A Codex killed mid-turn writes no end, and
    /// one resumed later appends to the same file, so a turn older than the process is not live.
    var turnStarted: String?
    /// Codex writes the session's running total in every count, so the newest count is the total
    /// (it is never a sum of rows).
    var total: CodexTokens?
    /// The newest reply's: what fills the context window.
    var last: CodexTokens?
    var contextWindow: Int?
    /// The shortest window first.
    var limits: [CodexWindow] = []
    /// The time of the row that reported `limits` (ISO 8601, as written): they move only when
    /// Codex makes a request.
    var limitsAt: String?
    var plan: String?
    /// Finished commands, file changes and MCP calls, oldest first. Codex writes a step only once
    /// it is over, so none is ever running.
    var steps: [SessionStep] = []
    /// The time of the newest row read (of the kinds read, so not a reply still streaming), as written (ISO 8601).
    var lastEvent: String?
}

/// Builds a `CodexSummary` from session file rows.
struct CodexSummaryBuilder {
    private(set) var summary = CodexSummary()
    /// Lines handed to the JSON parser (for the checks): only rows of a kind the summary uses.
    private(set) var parsedLines = 0
    private var sawMeta = false
    /// The first row read was not the file's description, or the reader dropped the file's first
    /// row (longer than `GrowingFile.longestLine`, `firstRowDropped`): nothing of the file is taken,
    /// since it may be a subagent's, and a later description is another thread's.
    private(set) var undescribed = false
    /// The kinds of row read. Codex writes "timestamp", "ordinal", "type" and the payload's "type"
    /// first, so a line's first bytes name its kind, and the rest is never parsed: reasoning rows
    /// carry large encrypted blobs and world_state rows the full instructions. With the quotes, a
    /// kind's name inside some other row's text (where its quotes are escaped) does not match.
    // ponytail: a substring test on the first 160 bytes. Should Codex ever write the type later in
    // the line, those rows are skipped and the panels show less (never wrong figures); then parse
    // every row whose kind is not known to be large.
    private static let kinds = ["session_meta", "turn_context", "token_count", "task_started", "task_complete", "turn_aborted",
                                "thread_settings_applied", "item_completed"].map { Data("\"\($0)\"".utf8) }

    /// The file's first row was too long to read: whatever follows (a later description, or only
    /// rows of kinds not read) is not this file's description.
    mutating func firstRowDropped() { undescribed = true }

    mutating func add(line: Data) {
        let head = line.prefix(160)
        guard Self.kinds.contains(where: { head.range(of: $0) != nil }) else { return }
        parsedLines += 1
        guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        add(row)
    }

    mutating func add(_ row: [String: Any]) {
        let payload = row["payload"] as? [String: Any] ?? [:]
        let kind = text(row["type"])
        if !sawMeta && kind != "session_meta" { undescribed = true }
        guard !undescribed else { return }
        let stamp = text(row["timestamp"])
        if let stamp { summary.lastEvent = stamp }
        switch kind {
        case "session_meta": meta(payload)
        case "turn_context": settings(model: payload["model"], effort: payload["effort"])
        case "event_msg":
            switch text(payload["type"]) {
            case "task_started":
                (summary.busy, summary.turnStarted) = (true, stamp)
                if let window = size(payload["model_context_window"]) { summary.contextWindow = window }
            case "task_complete", "turn_aborted": summary.busy = false
            case "thread_settings_applied":
                let settings = payload["thread_settings"] as? [String: Any] ?? [:]
                self.settings(model: settings["model"], effort: settings["reasoning_effort"])
            case "token_count": tokens(payload, at: stamp)
            case "item_completed": item(payload["item"] as? [String: Any] ?? [:])
            default: break
            }
        default: break
        }
    }

    /// The file's own thread is described first; a later description (a resumed or forked file can
    /// carry another thread's) is not this one.
    private mutating func meta(_ meta: [String: Any]) {
        guard !sawMeta else { return }
        sawMeta = true
        summary.sessionID = text(meta["id"])
        summary.cwd = text(meta["cwd"])
        summary.version = text(meta["cli_version"])
        summary.isSubagent = CodexSessions.isSubagent(meta: meta)
    }

    /// The newest of a turn's context and the thread's settings wins; a row that leaves one out keeps the earlier one.
    private mutating func settings(model: Any?, effort: Any?) {
        if let model = text(model) { summary.model = model }
        if let effort = text(effort) { summary.effort = effort }
    }

    private mutating func tokens(_ payload: [String: Any], at stamp: String?) {
        // Codex: "Optional means unknown". A count without it keeps the earlier figures.
        if let info = payload["info"] as? [String: Any] {
            if let total = (info["total_token_usage"] as? [String: Any]).flatMap({ CodexTokens($0) }) { summary.total = total }
            if let last = (info["last_token_usage"] as? [String: Any]).flatMap({ CodexTokens($0) }) { summary.last = last }
            if let window = size(info["model_context_window"]) { summary.contextWindow = window }
        }
        if let limits = payload["rate_limits"] as? [String: Any] {
            summary.limits = ["primary", "secondary"].compactMap { slot in CodexSessions.window(limits[slot]).map { var w = $0; w.slot = slot; return w } }
                .sorted { ($0.minutes ?? .max) < ($1.minutes ?? .max) }
            summary.limitsAt = stamp
            summary.plan = text(limits["plan_type"])
        }
    }

    private mutating func item(_ item: [String: Any]) {
        guard let id = text(item["id"]) else { return }
        let state: SessionStep.State = text(item["status"]) == "completed" ? .done : .failed
        let step: SessionStep
        switch text(item["type"]) {
        case "CommandExecution":
            guard let script = Self.script(item["command"]) else { return }
            step = SessionStep(id: id, tool: "Shell", title: "Shell  " + script, state: state)
        case "FileChange":
            // Keyed by path. JSON keeps no order, so the first path in sorted order names the step.
            let paths = (item["changes"] as? [String: Any] ?? [:]).keys.sorted()
            guard let first = paths.first else { return }
            let name = (first as NSString).lastPathComponent + (paths.count > 1 ? " and \(paths.count - 1) more" : "")
            step = SessionStep(id: id, tool: "Edit", title: "Edit  " + name, state: state, path: first)
        case "McpToolCall":
            guard let server = text(item["server"]), let tool = text(item["tool"]) else { return }
            step = SessionStep(id: id, tool: "mcp__\(server)__\(tool)", title: "\(server) · \(tool)", state: state)
        default: return
        }
        // A step written again (a resumed session) is the same step.
        if let i = summary.steps.firstIndex(where: { $0.id == id }) { summary.steps[i] = step; return }
        summary.steps.append(step)
        if summary.steps.count > SessionSummary.keptSteps * 2 { summary.steps.removeFirst(summary.steps.count - SessionSummary.keptSteps) }
    }

    /// What a command step is called: Codex runs every command as `[shell, "-lc" or "-c", script]`,
    /// so it is the script's first line, without the wrapper.
    static func script(_ command: Any?) -> String? {
        let parts = (command as? [Any])?.compactMap { $0 as? String } ?? [text(command)].compactMap { $0 }
        let script = parts.count == 3 && ["-lc", "-c"].contains(parts[1]) ? parts[2] : parts.joined(separator: " ")
        let line = script.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        return line.map { String($0.prefix(80)) }
    }

    private func size(_ value: Any?) -> Int? { number(value).flatMap { $0 > 0 && $0 < 1e9 ? Int($0) : nil } }
}

/// One look at the Codex in front of a tab.
struct CodexSnapshot: Equatable, Sendable {
    var ref: CodexSessionRef
    /// Empty while no session file of the thread's own is read (see `ref.rollout`).
    var summary: CodexSummary
    /// The thread's name, when Codex has named it (`session_index.jsonl`).
    var title: String?
    /// When the session file last changed. Its rows' own times say when Codex wrote each row, not
    /// how fresh the file is.
    var modified: Date?
}

enum CodexSessions {
    /// The plain files process `pid` has open for writing (a reader such as `tail -f` is not a
    /// writer). Same user only, no root needed; nothing for a process that may not be inspected.
    static func writtenFiles(_ pid: pid_t) -> [String] {
        let need = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard need > 0 else { return [] }
        // Room for a few more opened in between.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(need) / MemoryLayout<proc_fdinfo>.stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
        guard got > 0 else { return [] }
        var paths: [String] = []
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                  info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if !path.isEmpty { paths.append(path) }
        }
        return paths
    }

    /// `…/sessions/YYYY/MM/DD/rollout-*.jsonl`, the layout Codex's recorder makes (compressed old
    /// ones end in `.zst` and are never written to).
    static func isRollout(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 6 else { return false }
        func digits(_ part: Substring, _ count: Int) -> Bool { part.count == count && part.allSatisfy { $0.isASCII && $0.isNumber } }
        let n = parts.count
        return parts[n - 5] == "sessions" && digits(parts[n - 4], 4) && digits(parts[n - 3], 2) && digits(parts[n - 2], 2)
            && parts[n - 1].hasPrefix("rollout-") && parts[n - 1].hasSuffix(".jsonl")
    }

    /// `$CODEX_HOME`, from where its session file lies (the process's own environment can't be read).
    static func home(of rollout: URL) -> URL {
        (0..<5).reduce(rollout) { url, _ in url.deletingLastPathComponent() }
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN)) // PROC_PIDPATHINFO_MAXSIZE, which Swift does not import
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
    }

    /// The tab's Codex: the first of `pids` writing a session file of its own thread (a subagent
    /// thread's file is left out); else the first whose program is named "codex", which has not
    /// written its file yet (or writes only subagent threads' files: `withheld`). The `codex` on PATH is a Node script that replaces itself with the
    /// native program, or on an older Node starts it as a child in the same process group: either
    /// way the native one is among the job's processes.
    static func find(pids: [pid_t], isSubagent: (String) -> Bool, executable: (pid_t) -> String? = executablePath,
                     arguments: (pid_t) -> [String] = { processArguments($0) }) -> CodexSessionRef? {
        guard var ref = codex(pids: pids, isSubagent: isSubagent, executable: executable) else { return nil }
        ref.besideClaude = pids.prefix(64).contains { pid in
            let program = executable(pid)
            if isClaudeCode(program) { return true }
            // An npm install runs as `node <…/bin/claude>`, or, once it has named itself, as "claude"
            // (its arguments rewritten). Codex's own launcher is a node too, running `…/bin/codex`.
            guard program.map({ ($0 as NSString).lastPathComponent == "node" }) == true else { return false }
            let args = arguments(pid)
            return isClaudeCode(args.first) || isClaudeCode(args.dropFirst().first { !$0.hasPrefix("-") })
        }
        return ref
    }

    private static func codex(pids: [pid_t], isSubagent: (String) -> Bool, executable: (pid_t) -> String?) -> CodexSessionRef? {
        var named: CodexSessionRef?
        for pid in pids.prefix(64) {
            let held = Set(writtenFiles(pid).filter(isRollout))
            let own = held.filter { !isSubagent($0) }.sorted()
            if own.count == 1 { return CodexSessionRef(pid: pid, started: ClaudeSessions.processStart(pid), rollout: URL(fileURLWithPath: own[0])) }
            // Better nothing than the wrong session.
            if own.count > 1 { return CodexSessionRef(pid: pid, started: ClaudeSessions.processStart(pid), rollout: nil, ambiguous: true) }
            if named == nil, executable(pid).map({ ($0 as NSString).lastPathComponent == "codex" }) == true {
                // Writing only subagent threads' files is not "no file yet".
                named = CodexSessionRef(pid: pid, started: ClaudeSessions.processStart(pid), rollout: nil, withheld: !held.isEmpty)
            }
        }
        return named
    }

    /// Claude Code's own program, or the script node runs for it: the native one is
    /// `…/claude/versions/<version>` (the `claude` on PATH links to it), Homebrew's and npm's link are
    /// named `claude`, and npm's script lies in `@anthropic-ai/claude-code/`.
    // ponytail: a Claude Code run by bun or deno, or by a node given an option with a value before
    // the script, is not told apart (its tab ranks as before); match those programs too if one shows.
    static func isClaudeCode(_ path: String?) -> Bool {
        guard let path else { return false }
        return (path as NSString).lastPathComponent == "claude" || path.contains("/claude/versions/") || path.contains("/@anthropic-ai/claude-code/")
    }

    /// A process's first `limit` arguments (`KERN_PROCARGS2`: their count, the program's path and
    /// its padding, then the arguments), exactly that many, never running into its environment.
    /// Same user only; nothing for a process that may not be inspected.
    static func processArguments(_ pid: pid_t, limit: Int = 4) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let count = min(Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }), limit)
        var i = 4
        while i < size, buffer[i] != 0 { i += 1 } // the program's path
        while i < size, buffer[i] == 0 { i += 1 } // its padding
        var args: [String] = []
        while args.count < count, i < size {
            let end = buffer[i..<size].firstIndex(of: 0) ?? size
            args.append(String(decoding: buffer[i..<end], as: UTF8.self))
            i = end + 1
        }
        return args
    }

    /// A subagent thread's file says so in its first row: `source` is `{"subagent": …}`, and newer
    /// Codex versions also write `thread_source: "subagent"`.
    static func isSubagent(meta: [String: Any]) -> Bool {
        (meta["source"] as? [String: Any])?["subagent"] != nil || text(meta["thread_source"]) == "subagent"
    }

    /// Whether a session file is a subagent thread's, from its first row (which Codex writes first,
    /// about 23 kB): nil while that row is not whole, or when it is no session description.
    static func isSubagent(path: String) -> Bool? { firstMeta(path: path).map(isSubagent(meta:)) }

    /// A session file's description: its first row's payload when that row is its `session_meta`.
    /// nil while that row is not whole, or when the first row is any other (a later description,
    /// as a resumed or forked file can carry, is another thread's).
    static func firstMeta(path: String) -> [String: Any]? {
        guard let line = GrowingFile(path: path).read(budget: 1 << 20).lines.first,
              let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], text(row["type"]) == "session_meta" else { return nil }
        return row["payload"] as? [String: Any]
    }

    static func window(_ value: Any?) -> CodexWindow? {
        guard let window = value as? [String: Any], let used = number(window["used_percent"]), used >= 0 else { return nil }
        return CodexWindow(minutes: number(window["window_minutes"]).flatMap { $0 > 0 && $0 < 1e7 ? Int($0) : nil }, usedPercent: min(used, 100),
                           resetsAt: number(window["resets_at"]).flatMap { $0 > 0 && $0 < 1e11 ? Date(timeIntervalSince1970: $0) : nil })
    }

    /// Codex's own "context left" turned into "used", so the two always add up to 100. Its TUI
    /// takes the newest reply's tokens and leaves out 12 000 that are always there (the
    /// instructions and tools): left = round((window − 12 000 − max(tokens − 12 000, 0)) / (window − 12 000) · 100).
    /// nil when the window is not known.
    static func contextUsedPercent(tokens: Int, window: Int) -> Int? {
        let baseline = 12_000
        guard window > 0 else { return nil }
        guard window > baseline else { return 100 }
        let room = Double(window - baseline), used = Double(max(saturating(tokens, -baseline), 0))
        let left = (min(max((room - used) / room, 0), 1) * 100).rounded()
        return 100 - Int(left)
    }

    /// The name `codex resume` shows for a thread: the newest row for it in `<home>/session_index.jsonl`
    /// (appended to, so the last one). nil when that file is a link, over 1 MB, or names it nowhere.
    static func threadName(id: String, home: URL) -> String? {
        guard let data = boundedFile(at: home.appendingPathComponent("session_index.jsonl").path, limit: 1 << 20, followLinks: false) else { return nil }
        var name: String?
        for line in data.split(separator: 10) {
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], text(row["id"]) == id,
                  let found = text(row["thread_name"]) else { continue }
            name = String(found.prefix(120))
        }
        return name
    }
}

/// Reads Codex sessions on the monitor's queue, never the main thread. Keeps a reader per session
/// file, so a look reads only what was added since the last one. Not thread-safe: used from one queue only.
final class CodexSessionReader: @unchecked Sendable {
    private struct Reading { let file: GrowingFile; var builder = CodexSummaryBuilder() }
    private var files: [String: Reading] = [:]
    /// Most recently looked at last; the oldest readers go when there are too many.
    private var recent: [String] = []
    /// Session files kept read, as for Claude Code's transcripts. (A test sets fewer.)
    var keptFiles = 6
    /// Whether each session file held open is a subagent thread's, asked once per file: a file
    /// replaced under the same name is asked again.
    private var roles: [String: (dev: dev_t, ino: ino_t, subagent: Bool)] = [:]
    /// The index is read again only when it changes.
    private var index: (path: String, stamp: [Int], id: String, name: String?)?
    /// How many session readers and file roles are held (for the checks).
    var cachedFiles: (files: Int, roles: Int) { (files.count, roles.count) }
    /// How many lines of a session file were parsed so far (for the checks).
    func parsedLines(_ path: String) -> Int? { files[path]?.builder.parsedLines }

    func snapshot(pids: [pid_t]) -> CodexSnapshot? {
        var asked: Set<String> = []
        let found = CodexSessions.find(pids: pids, isSubagent: { asked.insert($0); return self.isSubagent($0) })
        // Only the files held now are remembered.
        roles = roles.filter { asked.contains($0.key) }
        guard let ref = found else { return nil }
        // ponytail: after a write error Codex closes its file and opens it again; a look in
        // between reads "no session file yet" for 1.5 s. Keep the last file for a look or two if
        // that ever shows.
        guard let rollout = ref.rollout else { return CodexSnapshot(ref: ref, summary: CodexSummary()) }
        let built = read(rollout.path), summary = built.summary
        // Its description was too long to read, or its first row read was not one: whose thread it
        // is cannot be told, so it is not shown, and it ranks as unproven (below a Claude status document).
        guard !built.undescribed else { var ref = ref; (ref.rollout, ref.unreadable) = (nil, true); return CodexSnapshot(ref: ref, summary: CodexSummary()) }
        // A subagent's file its first row could not tell (a row over 1 MB, or a file cut and written
        // again in place): its figures are not the tab's thread's.
        guard !summary.isSubagent else { var ref = ref; (ref.rollout, ref.withheld) = (nil, true); return CodexSnapshot(ref: ref, summary: CodexSummary()) }
        var st = stat()
        let modified = lstat(rollout.path, &st) == 0 ? Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9) : nil
        return CodexSnapshot(ref: ref, summary: summary, title: summary.sessionID.flatMap { name(id: $0, home: CodexSessions.home(of: rollout)) }, modified: modified)
    }

    private func isSubagent(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        if let known = roles[path], known.dev == st.st_dev, known.ino == st.st_ino { return known.subagent }
        // Its first row still being written (or too long to read here): taken as the thread's own
        // for now, which at worst makes the look ambiguous, or, once the full read finds it is a
        // subagent's, shows no figures (`snapshot`), rather than wrong ones.
        guard let subagent = CodexSessions.isSubagent(path: path) else { return false }
        roles[path] = (st.st_dev, st.st_ino, subagent)
        return subagent
    }

    private func name(id: String, home: URL) -> String? {
        let path = home.appendingPathComponent("session_index.jsonl").path
        var st = stat()
        let stamp = lstat(path, &st) == 0 ? [Int(st.st_ino), Int(st.st_size), Int(st.st_mtimespec.tv_sec), Int(st.st_mtimespec.tv_nsec)] : []
        if let known = index, known.path == path, known.stamp == stamp, known.id == id { return known.name }
        let name = CodexSessions.threadName(id: id, home: home)
        index = (path, stamp, id, name)
        return name
    }

    /// Everything added to the file since the last look, read to its end.
    private func read(_ path: String) -> CodexSummaryBuilder {
        var reading = files[path] ?? Reading(file: GrowingFile(path: path))
        for _ in 0..<64 { // 64 × 32 MB, as for a transcript
            let (lines, restarted) = reading.file.read()
            // Replaced or cut: the counts are rebuilt from what the file says now.
            if restarted { reading.builder = CodexSummaryBuilder() }
            if reading.file.firstLineDropped { reading.builder.firstRowDropped() }
            if lines.isEmpty { break }
            for line in lines { reading.builder.add(line: line) }
        }
        files[path] = reading
        recent.removeAll { $0 == path }
        recent.append(path)
        while recent.count > keptFiles { files.removeValue(forKey: recent.removeFirst()) }
        return reading.builder
    }
}

// MARK: - In the inspector

extension SessionPresentation {
    /// A turn's start written before the process started: an earlier process's, cut off (unknown = not).
    static func turnBefore(_ process: Date?, _ turn: String?) -> Bool {
        guard let process, let turn = InspectorFormat.date(turn) else { return false }
        return turn < process
    }

    /// What Codex's session file says, in the inspector's words (`make` decides when Codex speaks
    /// for the tab). Only what Codex reports: it records no cost, subagents, skills, plugins or MCP
    /// servers, so those are not shown rather than shown as zero. Its plan windows are its own
    /// account's and belong to this tab alone.
    mutating func fill(codex: CodexSnapshot, waiting: Bool, working: Bool, now: Date) {
        let s = codex.summary, ref = codex.ref, read = ref.rollout != nil
        provider = .codex
        source = SessionSource(label: "Codex session file (internal format" + (s.version.map { ", Codex \($0)" } ?? "") + ")",
                               unsupported: [.subagents, .integrations, .skills, .plugins, .mcp],
                               unsupportedNote: "Not read for Codex sessions: subagents, skills, plugins, MCP servers, cost.")
        title = ref.ambiguous ? "Codex · several sessions" : codex.title ?? s.cwd.map { "Codex · " + ($0 as NSString).lastPathComponent } ?? "Codex"
        model = [s.model, s.effort].compactMap { $0 }.joined(separator: " ")
        if model?.isEmpty == true { model = nil }
        started = ref.started
        sessionNote = ref.ambiguous ? "This Codex writes several sessions of its own; none is shown rather than the wrong one."
            : ref.withheld ? "The only session file this Codex writes is a subagent thread's, so its figures are not shown here."
            : ref.unreadable ? "This Codex's session file does not start with its description (its first row is over 8 MB, or not one), so whose session it is cannot be told and its figures are not shown."
            : !read ? "No session file yet: Codex writes it with the first message."
            : s.lastEvent == nil ? "Nothing read from this session file yet." : nil
        // Codex records no running command (only finished ones), so "Working" is all that is known.
        if waiting {
            (activity, activityTone) = ("Waiting for input", .warning)
        } else if s.busy && !Self.turnBefore(ref.started, s.turnStarted) || working {
            (activity, activityTone, activityBusy) = ("Working", .working, true)
        } else if !read {
            // Several files, only a subagent's, or one that cannot be read: what this Codex does is not known.
            if !ref.ambiguous && !ref.withheld && !ref.unreadable { (activity, activityTone) = ("Starting", .muted) }
        } else {
            (activity, activityTone) = ("Idle", .muted)
        }
        guard read else { return }

        contextSize = s.contextWindow
        contextUsed = s.last?.total
        if let used = s.last?.total, let window = s.contextWindow, let percent = CodexSessions.contextUsedPercent(tokens: used, window: window) {
            (contextPercent, contextFraction) = (percent, Double(percent) / 100)
        }
        // A window whose reset time has passed is over. The figures move only when Codex makes a
        // request, so they are a stored reading, with its time.
        let open = s.limits.filter { ($0.resetsAt ?? .distantFuture) > now }
        limits = open.map { Limit(label: Self.limitLabel(minutes: $0.minutes, slot: $0.slot), percent: Int(min(max($0.usedPercent, 0), 100).rounded(.down)), resetsAt: $0.resetsAt) }
        limitsNote = !open.isEmpty ? .shown : s.limits.isEmpty ? .notReported : .reset
        (limitsCached, limitsFetched) = open.isEmpty ? (false, nil) : (true, InspectorFormat.date(s.limitsAt))
        codexTokens = s.total
        recent = Array(s.steps.suffix(5).reversed())
        transcriptRead = s.lastEvent != nil
        updated = codex.modified
    }
}

// MARK: - Checks

extension CodexSessions {
    static let fixtureSession = "01a1ce65-0000-7000-8000-000000000001"

    /// One row of a session file, as Codex writes it (compact, kind first).
    static func fixtureRow(_ ordinal: Int, _ type: String, _ payload: String) -> String {
        #"{"timestamp":"2026-11-12T01:00:\#(String(format: "%02d", ordinal % 60)).000Z","ordinal":\#(ordinal),"type":"\#(type)","payload":\#(payload)}"#
    }

    static func fixtureTokens(_ input: Int, _ cached: Int, _ output: Int, _ reasoning: Int, _ total: Int) -> String {
        #"{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":\#(reasoning),"total_tokens":\#(total)}"#
    }

    /// A Codex home in `root` with one session file (the real key names, made-up content, shaped
    /// after a real one of Codex 0.166.0) and a thread index naming it. The session is mid-turn:
    /// two replies counted, the plan's weekly window at 88%. Returns the session file; a stand-in
    /// for Codex holds it open for writing.
    @discardableResult
    static func writeFixture(_ root: URL) -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        let id = fixtureSession
        let rollout = root.appendingPathComponent("sessions/2026/11/12/rollout-2026-11-12T10-00-00-\(id).jsonl")
        try? fm.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let resets = Int(Date().timeIntervalSince1970) + 3 * 86_400
        let limits = #""rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":88.0,"window_minutes":10080,"resets_at":\#(resets)},"secondary":null,"credits":{"has_credits":false},"plan_type":"team"}"#
        let rows = [
            fixtureRow(0, "session_meta", #"{"id":"\#(id)","timestamp":"2026-11-12T01:00:00.000Z","cwd":"/tmp/x y","originator":"codex-tui","cli_version":"0.166.0","source":"cli","thread_source":"user","model_provider":"openai","base_instructions":"You are Codex."}"#),
            // Large rows of kinds that are never parsed, one naming a kind read in its text.
            fixtureRow(1, "world_state", #"{"full":true,"state":"\#(String(repeating: "w", count: 200_000))"}"#),
            fixtureRow(2, "response_item", #"{"type":"reasoning","summary":["token_count rows"],"encrypted_content":"gAAAA\#(String(repeating: "e", count: 4000))"}"#),
            fixtureRow(3, "turn_context", #"{"turn_id":"t1","cwd":"/tmp/x y","model":"gpt-x","effort":"high"}"#),
            fixtureRow(4, "event_msg", #"{"type":"thread_settings_applied","thread_id":"\#(id)","thread_settings":{"model":"gpt-6.1-sol","reasoning_effort":"xhigh"}}"#),
            fixtureRow(5, "event_msg", #"{"type":"task_started","turn_id":"t1","model_context_window":475000}"#),
            fixtureRow(6, "event_msg", #"{"type":"item_completed","turn_id":"t1","item":{"type":"CommandExecution","id":"c1","command":["/bin/zsh","-lc","make test"],"status":"completed","exit_code":0}}"#),
            fixtureRow(7, "event_msg", #"{"type":"item_completed","turn_id":"t1","item":{"type":"CommandExecution","id":"c2","command":["/bin/bash","-c","\n  make test  \necho again"],"status":"failed","exit_code":1}}"#),
            fixtureRow(8, "event_msg", #"{"type":"item_completed","turn_id":"t1","item":{"type":"FileChange","id":"f1","changes":{"/a/Parser.swift":{"type":"update","unified_diff":"@@ -1 +1 @@","move_path":null}},"status":"completed"}}"#),
            fixtureRow(9, "event_msg", #"{"type":"token_count","info":{"total_token_usage":\#(fixtureTokens(24427, 7168, 5, 0, 24432)),"last_token_usage":\#(fixtureTokens(24427, 7168, 5, 0, 24432)),"model_context_window":475000},\#(limits)}"#),
            fixtureRow(10, "event_msg", #"{"type":"task_complete","turn_id":"t1","duration_ms":4487}"#),
            fixtureRow(11, "event_msg", #"{"type":"task_started","turn_id":"t2","model_context_window":475000}"#),
            fixtureRow(12, "event_msg", #"{"type":"token_count","info":{"total_token_usage":\#(fixtureTokens(54427, 31168, 505, 200, 54932)),"last_token_usage":\#(fixtureTokens(30000, 24000, 500, 200, 30500)),"model_context_window":475000},\#(limits)}"#),
        ]
        try? Data((rows.joined(separator: "\n") + "\n").utf8).write(to: rollout)
        let index = [#"{"id":"\#(id)","thread_name":"old","updated_at":"2026-11-12T01:00:00Z"}"#,
                     #"{"id":"\#(id)","thread_name":"Fix parser","updated_at":"2026-11-12T01:00:05Z"}"#,
                     #"{"id":"01a1ce65-0000-7000-8000-00000000ffff","thread_name":"Another thread","updated_at":"2026-11-12T01:00:09Z"}"#]
        try? Data((index.joined(separator: "\n") + "\n").utf8).write(to: root.appendingPathComponent("session_index.jsonl"))
        return rollout
    }

    /// Builds a Codex home in `tmp` by hand and reads it back, the way the app finds it: from the
    /// files this process holds open for writing. Never looks at the user's own Codex folder.
    /// Empty = all good.
    static func selfCheck(in tmp: URL) -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        let fm = FileManager.default
        let root = tmp.appendingPathComponent("codex-check", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        // The system names an open file by its real path (/private/var/…, not /var/…).
        func real(_ url: URL) -> String { realpath(url.path, nil).map { defer { free($0) }; return String(cString: $0) } ?? url.path }
        func append(_ text: String, to url: URL) {
            guard let handle = FileHandle(forWritingAtPath: url.path) else { return }
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            handle.closeFile()
        }
        var held: [Int32] = []
        func hold(_ url: URL, _ flags: Int32 = O_WRONLY | O_APPEND) { let fd = open(url.path, flags); if fd >= 0 { held.append(fd) } }
        func release() { held.forEach { close($0) }; held = [] }
        defer { release() }
        let me = getpid()

        // The rules on their own.
        let rollout = writeFixture(root.appendingPathComponent("home", isDirectory: true))
        var built = CodexSummaryBuilder()
        let fixtureFile = GrowingFile(path: rollout.path)
        for line in fixtureFile.read().lines { built.add(line: line) }
        let s = built.summary
        expect(built.parsedLines == 11, "only rows of the kinds read are parsed (no world_state, no reasoning): \(built.parsedLines)")
        expect(s.sessionID == fixtureSession && s.cwd == "/tmp/x y" && s.version == "0.166.0" && !s.isSubagent && s.contextWindow == 475_000,
               "the session's description: \(String(describing: s.sessionID)) \(String(describing: s.version)) \(s.isSubagent)")
        expect(s.total == CodexTokens(input: 54427, cachedInput: 31168, output: 505, reasoningOutput: 200, total: 54932) && s.total?.blended == 23764
               && s.last?.total == 30500, "tokens are the newest running total, never a sum of counts: \(String(describing: s.total)) blended \(String(describing: s.total?.blended))")
        expect(CodexTokens(["input_tokens": 10, "output_tokens": 2, "total_tokens": NSNull()])?.total == 12, "a total written as null is input plus output")
        expect(CodexTokens(["output_tokens": 5, "cached_input_tokens": 3]) == nil && CodexTokens(["total_tokens": 54932]) == nil
               && CodexTokens(["input_tokens": 1, "output_tokens": true]) == nil && CodexTokens(["input_tokens": 0, "output_tokens": 0])?.total == 0,
               "counts without both input and output are not reported (a total alone would show its parts as 0); a reported 0 is 0")
        expect(s.model == "gpt-6.1-sol" && s.effort == "xhigh", "the newest settings beat an older turn's: \(String(describing: s.model)) \(String(describing: s.effort))")
        expect(s.busy && s.turnStarted == "2026-11-12T01:00:11.000Z", "a turn started and not ended is busy, since its row's time: \(String(describing: s.turnStarted))")
        expect(s.steps.map { "\($0.title) \($0.state) \($0.path ?? "-")" } == ["Shell  make test done -", "Shell  make test failed -", "Edit  Parser.swift done /a/Parser.swift"],
               "steps: the script's first line without its shell, a file change opens its file: \(s.steps.map(\.title))")
        expect(s.limits.map { "\($0.minutes ?? -1) \($0.usedPercent)" } == ["10080 88.0"] && (s.limits.first?.resetsAt ?? .distantPast) > Date()
               && s.plan == "team" && s.limitsAt == "2026-11-12T01:00:12.000Z", "the plan's window from the newest count: \(s.limits) \(String(describing: s.limitsAt))")
        expect(contextUsedPercent(tokens: 30500, window: 475_000) == 4 && contextUsedPercent(tokens: 12000, window: 475_000) == 0
               && contextUsedPercent(tokens: 475_000, window: 475_000) == 100 && contextUsedPercent(tokens: 120_000, window: 475_000) == 23
               && contextUsedPercent(tokens: 5000, window: 12000) == 100 && contextUsedPercent(tokens: 9, window: 0) == nil
               && contextUsedPercent(tokens: .min, window: 475_000) == 0 && contextUsedPercent(tokens: .max, window: 475_000) == 100,
               "context used as Codex counts it (newest reply, 12 000 tokens of baseline): \(String(describing: contextUsedPercent(tokens: 30500, window: 475_000)))")
        var more = CodexSummaryBuilder()
        for row in [fixtureRow(0, "session_meta", #"{"id":"first","source":{"subagent":"review"}}"#),
                    fixtureRow(1, "session_meta", #"{"id":"second","source":"cli"}"#),
                    fixtureRow(2, "event_msg", #"{"type":"item_completed","item":{"type":"FileChange","id":"f","changes":{"/b/z.swift":{"type":"add","content":"x"},"/b/a.swift":{"type":"delete"}},"status":"failed"}}"#),
                    fixtureRow(3, "event_msg", #"{"type":"item_completed","item":{"type":"McpToolCall","id":"m","server":"srv","tool":"get","status":"completed"}}"#),
                    fixtureRow(4, "event_msg", #"{"type":"item_completed","item":{"type":"McpToolCall","id":"m","server":"srv","tool":"get","status":"failed"}}"#),
                    fixtureRow(5, "event_msg", #"{"type":"item_completed","item":{"type":"CommandExecution","id":"s","command":"ls -la","status":"completed"}}"#),
                    fixtureRow(6, "event_msg", #"{"type":"item_completed","item":{"type":"Reasoning","id":"x"}}"#),
                    fixtureRow(7, "event_msg", #"{"type":"task_started"}"#), fixtureRow(8, "event_msg", #"{"type":"turn_aborted","reason":"interrupted"}"#),
                    // A count that says nothing about tokens still brings the newest windows, which are
                    // put shortest first whatever their order.
                    fixtureRow(9, "event_msg", #"{"type":"token_count","info":{"total_token_usage":{"input_tokens":1e30,"cached_input_tokens":-5,"output_tokens":-3},"last_token_usage":{"input_tokens":4,"output_tokens":1}}}"#),
                    // Figures left out: the earlier ones stay, they do not turn into zeros.
                    fixtureRow(9, "event_msg", #"{"type":"token_count","info":{"total_token_usage":{"output_tokens":7},"last_token_usage":{}}}"#),
                    fixtureRow(10, "event_msg", #"{"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":88,"window_minutes":10080},"secondary":{"used_percent":12.5,"window_minutes":300,"resets_at":1e30},"plan_type":"plus"}}"#),
                    fixtureRow(11, "event_msg", #"{"type":"thread_settings_applied","thread_settings":{"model":"gpt-z","reasoning_effort":"low"}}"#),
                    fixtureRow(12, "turn_context", #"{"model":"gpt-y"}"#),
                    "not json", "[1, 2]", #"{"type":"event_msg","payload":"token_count"}"#] {
            more.add(line: Data(row.utf8))
        }
        let m = more.summary
        expect(m.sessionID == "first" && m.isSubagent, "the file's first description is its own, a subagent's by its source: \(String(describing: m.sessionID))")
        expect(m.steps.map { "\($0.title) \($0.state) \($0.path ?? "-")" } == ["Edit  a.swift and 1 more failed /b/a.swift", "srv · get failed -", "Shell  ls -la done -"],
               "a change of several files, an MCP call written again, a plain command: \(m.steps.map { "\($0.title) \($0.state)" })")
        expect(!m.busy, "an interrupted turn is not busy")
        expect(m.total == CodexTokens(input: 1_000_000_000_000_000, cachedInput: 0, output: 0, reasoningOutput: 0, total: 1_000_000_000_000_000),
               "counts from a file anything can write are held in range: \(String(describing: m.total))")
        expect(m.limits.map { "\($0.minutes ?? -1) \($0.usedPercent) \($0.resetsAt == nil) \($0.slot ?? "nil")" } == ["300 12.5 true secondary", "10080 88.0 true primary"] && m.plan == "plus"
               && m.total?.input == 1_000_000_000_000_000 && m.last?.total == 5, "a count without token figures keeps the tokens (the newest reply's too) and brings the windows, shortest first: \(m.limits) \(String(describing: m.last))")
        // A file whose first row was not read (longer than a line is read): it may be a subagent's,
        // so nothing of it is taken, not even after a later description (another thread's).
        var headless = CodexSummaryBuilder()
        for row in [fixtureRow(1, "event_msg", #"{"type":"token_count","info":{"total_token_usage":{"input_tokens":90,"output_tokens":10}}}"#),
                    fixtureRow(2, "session_meta", #"{"id":"other","source":"cli"}"#),
                    fixtureRow(3, "event_msg", #"{"type":"task_started"}"#)] { headless.add(line: Data(row.utf8)) }
        expect(headless.summary == CodexSummary(), "rows of a file whose description was not read are not taken: \(headless.summary)")
        expect(m.model == "gpt-y" && m.effort == "low", "the newest row's model, the effort an earlier row said: \(String(describing: m.model)) \(String(describing: m.effort))")
        expect(isSubagent(meta: ["source": ["subagent": ["thread_spawn": ["parent_thread_id": "p"]]]]) && isSubagent(meta: ["source": "cli", "thread_source": "subagent"])
               && !isSubagent(meta: ["source": "exec", "thread_source": "user"]) && !isSubagent(meta: ["source": "vscode"]), "who is a subagent thread")
        expect(isRollout("/h/sessions/2026/11/12/rollout-2026-11-12T10-00-00-x.jsonl") && !isRollout("/h/sessions/2026/11/12/notes.jsonl")
               && !isRollout("/h/archived_sessions/2026/11/12/rollout-x.jsonl") && !isRollout("/h/sessions/26/11/12/rollout-x.jsonl")
               && !isRollout("/h/sessions/2026/11/12/rollout-x.jsonl.zst") && !isRollout("sessions/2026/11/12/rollout-x.jsonl"), "which files are Codex session files")
        let named = find(pids: [111, 222, 333], isSubagent: { _ in false }, executable: { $0 == 111 ? "/opt/homebrew/bin/node" : "/x/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex" },
                         arguments: { _ in ["node", "/opt/homebrew/bin/codex"] })
        expect(named?.pid == 222 && named?.rollout == nil && named?.ambiguous == false && named?.withheld == false && named?.besideClaude == false,
               "a codex that has written no file yet is found by its program's name: \(String(describing: named))")
        // Claude Code's plugin runs codex as a child in Claude Code's own job.
        let underClaude = find(pids: [111, 222], isSubagent: { _ in false }, executable: { $0 == 111 ? "/Users/u/.local/share/claude/versions/2.1.322" : "/x/bin/codex" })
        expect(underClaude?.pid == 222 && underClaude?.besideClaude == true, "a codex in a job with Claude Code is marked as beside it: \(String(describing: underClaude))")
        expect([isClaudeCode("/opt/homebrew/Caskroom/claude-code/2.1.3/claude"), isClaudeCode("/Users/u/.local/share/claude/versions/2.1.322"),
                !isClaudeCode("/opt/homebrew/bin/node"), !isClaudeCode("/x/bin/codex"), !isClaudeCode("/x/claude-helper"), !isClaudeCode(nil)].allSatisfy { $0 },
               "Claude Code's program, native or Homebrew's")
        // npm's Claude Code is a node running its script, or named "claude" once it set its title;
        // a node running Codex's launcher, or a script of Claude Code's plugins, is not Claude Code.
        let npm = [["node", "/opt/homebrew/bin/claude"], ["claude", ""], ["node", "--no-warnings", "/n/lib/node_modules/@anthropic-ai/claude-code/cli.js"],
                   ["node", "/opt/homebrew/bin/codex"], ["node", "/Users/u/.claude/plugins/cache/openai-codex/codex/1.0.5/scripts/codex-companion.mjs", "task"]].map { args in
            find(pids: [111, 222], isSubagent: { _ in false }, executable: { $0 == 111 ? "/Users/u/.nvm/versions/node/v24.21.0/bin/node" : "/x/bin/codex" }, arguments: { _ in args })?.besideClaude == true
        }
        expect(npm == [true, true, true, false, false], "a codex beside npm's Claude Code, not beside a node running Codex or a plugin's script: \(npm)")
        expect(processArguments(getpid(), limit: 64) == Array(CommandLine.arguments.prefix(64)), "a process's arguments as it was given them, and no more: \(processArguments(getpid(), limit: 64))")
        expect(threadName(id: fixtureSession, home: home(of: rollout)) == "Fix parser"
               && threadName(id: "nobody", home: root.appendingPathComponent("home")) == nil, "the thread's newest name, not another thread's")
        let linked = root.appendingPathComponent("linked", isDirectory: true)
        try? fm.createDirectory(at: linked, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: linked.appendingPathComponent("session_index.jsonl"), withDestinationURL: root.appendingPathComponent("home/session_index.jsonl"))
        expect(threadName(id: fixtureSession, home: linked) == nil, "an index that is a link is not followed")

        // Finding the session from the files this process holds, then reading it as it grows.
        let reader = CodexSessionReader()
        let path = real(rollout)
        // Neither now nor the rows' own times: the file's freshness must be its own.
        let changed = Date(timeIntervalSince1970: 1_700_000_000)
        try? fm.setAttributes([.modificationDate: changed], ofItemAtPath: rollout.path)
        hold(rollout)
        let first = reader.snapshot(pids: [999_999, me])
        expect(first?.ref.pid == me && first?.ref.rollout?.path == path && first?.ref.started != nil && first?.title == "Fix parser"
               && first?.summary.total?.total == 54932, "the session file its process writes is the tab's: \(String(describing: first?.ref)) \(String(describing: first?.title))")
        expect(first.flatMap(\.modified).map { abs($0.timeIntervalSince(changed)) < 1 } == true, "the file's freshness is its own change time: \(String(describing: first?.modified))")
        expect(find(pids: [222, me], isSubagent: { _ in false }, executable: { $0 == 222 ? "/bin/codex" : nil })?.pid == me, "a process writing its session file beats one only named codex")
        let onlySubagents = find(pids: [me], isSubagent: { _ in true }, executable: { _ in "/x/codex" })
        expect(onlySubagents?.rollout == nil && onlySubagents?.withheld == true, "a codex writing only subagent threads' files is not one with no file yet: \(String(describing: onlySubagents))")
        append(fixtureRow(13, "event_msg", #"{"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":88.0,"window_minutes":10080},"secondary":{"used_percent":12.5,"window_minutes":300}}}"#) + "\n", to: rollout)
        // Renamed in Codex since the last look: the index is read again.
        append(#"{"id":"\#(fixtureSession)","thread_name":"Renamed"}"# + "\n", to: home(of: rollout).appendingPathComponent("session_index.jsonl"))
        let grown = reader.snapshot(pids: [me])
        expect(grown?.title == "Renamed", "a thread renamed since the last look has its new name: \(String(describing: grown?.title))")
        expect(grown?.summary.total?.total == 54932 && grown?.summary.limits.map(\.minutes) == [300, 10080] && reader.parsedLines(path) == 12,
               "a count added later is read then, and only it: \(String(describing: grown?.summary.limits)) parsed \(String(describing: reader.parsedLines(path)))")
        let ending = fixtureRow(14, "event_msg", #"{"type":"task_complete","turn_id":"t2"}"#)
        append(String(ending.prefix(50)), to: rollout)
        let half = reader.snapshot(pids: [me])
        append(String(ending.dropFirst(50)) + "\n", to: rollout)
        let whole = reader.snapshot(pids: [me])
        expect(half?.summary.busy == true && whole?.summary.busy == false && reader.parsedLines(path) == 13,
               "a row still being written is read once it is whole: \(String(describing: half?.summary.busy)) \(String(describing: whole?.summary.busy)) \(String(describing: reader.parsedLines(path)))")

        // Only a writer is the session's process; only a session file is a session.
        release()
        hold(rollout, O_RDONLY)
        let notes = rollout.deletingLastPathComponent().appendingPathComponent("notes.jsonl")
        try? Data().write(to: notes)
        hold(notes)
        expect(reader.snapshot(pids: [me]) == nil, "a file only read, and a file that is no session file, are not a session")
        release()

        // A subagent thread's file beside it is left out; two of the threads' own files are too many to tell.
        let sub = rollout.deletingLastPathComponent().appendingPathComponent("rollout-2026-11-12T10-05-00-01a1ce65-0000-7000-8000-000000000002.jsonl")
        try? Data((fixtureRow(0, "session_meta", #"{"id":"s2","source":{"subagent":{"thread_spawn":{"parent_thread_id":"\#(fixtureSession)","depth":1}}},"thread_source":"subagent"}"#) + "\n").utf8).write(to: sub)
        hold(sub); hold(rollout); hold(rollout)
        expect(reader.snapshot(pids: [me])?.ref.rollout?.path == path, "the thread's own file is chosen over a subagent's (and one file held twice is one)")
        let rolesHeld = reader.cachedFiles.roles
        // The same name, now another thread's own file: asked again, so two remain and none is picked.
        try? Data((fixtureRow(0, "session_meta", #"{"id":"s3","source":"exec"}"#) + "\n").utf8).write(to: sub, options: .atomic)
        release()
        hold(sub); hold(rollout)
        let two = reader.snapshot(pids: [me])
        expect(rolesHeld == 2 && two?.ref.ambiguous == true && two?.ref.rollout == nil && two?.summary == CodexSummary(),
               "several own session files in one process: no session is guessed: \(String(describing: two?.ref)) roles \(rolesHeld)")
        release()

        // A file replaced under the same name is read from its start: nothing of the old one stays.
        try? Data((fixtureRow(0, "session_meta", #"{"id":"\#(fixtureSession)"}"#) + "\n" + fixtureRow(1, "event_msg", #"{"type":"token_count","info":{"total_token_usage":{"input_tokens":90,"output_tokens":10}}}"#) + "\n").utf8)
            .write(to: rollout, options: .atomic)
        hold(rollout)
        let anew = reader.snapshot(pids: [me])?.summary
        expect(anew?.total?.total == 100 && anew?.model == nil && anew?.steps.isEmpty == true && anew?.limits.isEmpty == true && reader.parsedLines(path) == 2,
               "a replaced file is read anew: \(String(describing: anew?.total)) parsed \(String(describing: reader.parsedLines(path)))")

        // Only the newest sessions stay read, and only the files held now keep their role.
        let small = CodexSessionReader()
        small.keptFiles = 1
        _ = small.snapshot(pids: [me])
        _ = small.snapshot(pids: [me])
        expect(small.cachedFiles.files == 1 && small.parsedLines(path) == 2, "a session looked at again keeps its reader: \(small.cachedFiles) parsed \(String(describing: small.parsedLines(path)))")
        release()
        hold(sub)
        _ = small.snapshot(pids: [me])
        expect(small.cachedFiles == (1, 1) && small.parsedLines(path) == nil && small.parsedLines(real(sub)) == 1,
               "an older session's reader is let go: \(small.cachedFiles)")
        release()
        expect(small.snapshot(pids: [me]) == nil && small.cachedFiles.roles == 0, "when nothing is held, nothing is: \(small.cachedFiles)")

        // The thread's own file cut and written again in place (same file, shorter) as a subagent's:
        // its role was asked before, but its figures are not shown.
        hold(rollout)
        _ = reader.snapshot(pids: [me])
        var before = stat(), after = stat()
        lstat(rollout.path, &before)
        let cut = open(rollout.path, O_WRONLY | O_TRUNC)
        _ = (fixtureRow(0, "session_meta", #"{"id":"s6","source":{"subagent":"review"}}"#) + "\n").withCString { Darwin.write(cut, $0, strlen($0)) }
        close(cut)
        lstat(rollout.path, &after)
        let inPlace = reader.snapshot(pids: [me])
        expect(before.st_ino == after.st_ino && after.st_size < before.st_size && inPlace?.ref.rollout == nil && inPlace?.ref.withheld == true && inPlace?.summary == CodexSummary(),
               "a file cut and written again as a subagent's shows no figures: \(String(describing: inPlace?.ref)) \(String(describing: inPlace?.summary.sessionID))")
        release()
        // A subagent's file whose first row is too long to tell it by (over 1 MB), held alone: no figures either.
        let big = rollout.deletingLastPathComponent().appendingPathComponent("rollout-2026-11-12T10-09-00-01a1ce65-0000-7000-8000-000000000004.jsonl")
        try? Data((fixtureRow(0, "session_meta", #"{"id":"s5","source":{"subagent":"review"},"base_instructions":"\#(String(repeating: "b", count: 1_200_000))"}"#) + "\n"
                   + fixtureRow(1, "event_msg", #"{"type":"token_count","info":{"total_token_usage":{"input_tokens":90,"output_tokens":10}}}"#) + "\n").utf8).write(to: big)
        hold(big)
        let oversized = reader.snapshot(pids: [me])
        expect(oversized?.ref.rollout == nil && oversized?.ref.withheld == true && oversized?.summary == CodexSummary(),
               "a subagent's file with a first row over 1 MB shows no figures: \(String(describing: oversized?.ref)) \(String(describing: oversized?.summary.total))")
        release()
        // The same with a first row longer than any line is read (over 8 MB): it is dropped, so the
        // file is not proven a subagent's, and nothing after it is shown as the thread's own. First
        // that row alone, still being written; then ended, and followed by a readable description
        // (another thread's) and a row of a kind not read: still unreadable.
        let huge = rollout.deletingLastPathComponent().appendingPathComponent("rollout-2026-11-12T10-10-00-01a1ce65-0000-7000-8000-000000000005.jsonl")
        let hugeRow = fixtureRow(0, "session_meta", #"{"id":"s7","source":{"subagent":"review"},"base_instructions":"\#(String(repeating: "b", count: GrowingFile.longestLine))"}"#)
        try? Data(hugeRow.dropLast().utf8).write(to: huge)
        hold(huge)
        let unended = reader.snapshot(pids: [me])
        if let tail = FileHandle(forWritingAtPath: huge.path) {
            tail.seekToEndOfFile()
            tail.write(Data((String(hugeRow.suffix(1)) + "\n" + fixtureRow(1, "session_meta", #"{"id":"s8","source":"cli"}"#) + "\n"
                             + fixtureRow(2, "response_item", #"{"type":"reasoning","summary":[]}"#) + "\n").utf8))
            tail.closeFile()
        }
        let unread = reader.snapshot(pids: [me])
        expect([unended, unread].allSatisfy { $0?.ref.rollout == nil && $0?.ref.unreadable == true && $0?.ref.withheld == false && $0?.summary == CodexSummary() },
               "a session file whose first row is over 8 MB shows no figures and is not taken as proven, not even after a readable description: "
                + "\(String(describing: unended?.ref)) \(String(describing: unread?.ref)) \(String(describing: unread?.summary.sessionID))")
        return failed
    }
}
