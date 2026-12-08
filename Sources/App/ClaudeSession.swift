import Foundation
import Darwin

// What the side panels and the status bar show about a Claude Code session running in a tab.
//
// Found with no setup: Claude Code keeps a small file per running process,
// `<config>/sessions/<pid>.json`, naming its session and folder, and writes the conversation to
// `<config>/projects/<folder>/<session id>.jsonl`. The app looks up the job in front of the tab's
// terminal and reads those files. Read-only: nothing under a Claude Code folder is ever written.
// Both are Claude Code's internal format (its docs say so): every field is optional, unknown rows
// and keys are skipped, and when the format changes the panels show less, never made-up numbers.

/// A Claude Code session found running in a tab.
struct ClaudeSessionRef: Equatable, Sendable {
    var pid: pid_t
    var sessionID: String
    var directory: String
    /// The name Claude Code shows for it (derived from the folder, or set with /rename).
    var name: String?
    /// What Claude Code says it is doing, as it writes it ("busy", "idle", "shell").
    var state: String?
    var transcript: URL
    /// When Claude Code says the session's process started.
    var started: Date? = nil
}

enum ClaudeSessions {
    /// Claude Code's folders: ~/.claude, and ~/.claude-<name> where a second account runs with
    /// CLAUDE_CONFIG_DIR. Only those holding a "sessions" folder.
    static func configFolders(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])
            .filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted()
        return names.map { home.appendingPathComponent($0, isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("sessions").path) }
    }

    /// The session of the first of `pids` that is a Claude Code with a session file.
    static func find(pids: [pid_t], in folders: [URL]) -> ClaudeSessionRef? {
        for pid in pids.prefix(64) {
            for folder in folders { if let found = session(pid: pid, in: folder) { return found } }
        }
        return nil
    }

    /// `<folder>/sessions/<pid>.json`, if it describes process `pid` as it runs now.
    static func session(pid: pid_t, in folder: URL, processStart: Date? = nil) -> ClaudeSessionRef? {
        guard let data = boundedFile(at: folder.appendingPathComponent("sessions/\(pid).json").path, limit: 64 * 1024, followLinks: false),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (doc["pid"] as? NSNumber)?.int32Value == pid,
              let id = doc["sessionId"] as? String, UUID(uuidString: id) != nil,
              let cwd = doc["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        // The system reuses process numbers: a file left by an earlier process with this number
        // says it started before the one running now.
        if let start = processStart ?? Self.processStart(pid), let started = number(doc["startedAt"]),
           started / 1000 < start.timeIntervalSince1970 - 5 { return nil }
        return ClaudeSessionRef(pid: pid, sessionID: id, directory: cwd, name: text(doc["name"]), state: text(doc["status"]),
                                transcript: transcript(id: id, directory: cwd, in: folder),
                                started: number(doc["startedAt"]).map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    /// `<folder>/projects/<folder name>/<id>.jsonl`. Claude Code turns every character of the
    /// working folder that is not a letter or digit into "-" (and shortens very long names), so
    /// when that guess misses, the project folders are searched for the file. A session that has
    /// written nothing yet has no file: the guess is returned, and reads as empty until it appears.
    static func transcript(id: String, directory: String, in folder: URL) -> URL {
        let projects = folder.appendingPathComponent("projects", isDirectory: true)
        let escaped = String(directory.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        let guess = projects.appendingPathComponent(escaped, isDirectory: true).appendingPathComponent(id + ".jsonl")
        if isPlainFile(guess.path) { return guess }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? [] {
            let candidate = projects.appendingPathComponent(name, isDirectory: true).appendingPathComponent(id + ".jsonl")
            if isPlainFile(candidate.path) { return candidate }
        }
        return guess
    }

    static func processStart(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return startDate(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    /// To the microsecond: a Codex resumed within the second its last one was killed in must still
    /// start after that one's cut-off turn (`SessionPresentation.turnBefore`).
    static func startDate(seconds: UInt64, microseconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(microseconds) / 1e6)
    }

    static func isPlainFile(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// Where Claude Code keeps its own settings and caches for a config folder: `~/.claude.json`
    /// for `~/.claude`, and inside the folder for one set with CLAUDE_CONFIG_DIR (which may be
    /// `~/.claude` itself, so that place is tried second).
    static func accountFiles(for folder: URL) -> [URL] {
        let inside = folder.appendingPathComponent(".claude.json")
        return folder.lastPathComponent == ".claude" ? [folder.deletingLastPathComponent().appendingPathComponent(".claude.json"), inside] : [inside]
    }

    /// The plan's usage windows as Claude Code last fetched them for its own /usage screen
    /// ("cachedUsageUtilization" in that file). It needs no setup, but it is Claude Code's own
    /// cache, not a published format: only the two windows and the weekly limits per model
    /// ("weekly_scoped" rows) are read, a window without a reset time is left out (nothing would
    /// ever say it is over), and anything else is ignored.
    static func cachedLimits(_ data: Data) -> CachedLimits? {
        guard let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cache = doc["cachedUsageUtilization"] as? [String: Any], let windows = cache["utilization"] as? [String: Any] else { return nil }
        // Only figures fetched for the account that is signed in now: after a sign-out, or with a
        // cache that does not say whose it is, they may be somebody else's.
        guard let signedIn = text((doc["oauthAccount"] as? [String: Any])?["accountUuid"]), signedIn == text(cache["accountUuid"]) else { return nil }
        let limits: [ClaudeStatus.Limit] = [("five_hour", "5-hour window"), ("seven_day", "Weekly")].compactMap { key, name in
            guard let window = windows[key] as? [String: Any], let used = number(window["utilization"]), used >= 0,
                  let resets = InspectorFormat.date(text(window["resets_at"])) else { return nil }
            return ClaudeStatus.Limit(name: name, usedPercent: min(used, 100), resetsAt: resets)
        }
        // Per model ("Fable"), named as Claude Code's Usage screen names it; a few at most, each once.
        // Each row on its own: one that is no object does not lose the others.
        var scoped: [ClaudeStatus.Limit] = []
        for row in (windows["limits"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) where text(row["kind"]) == "weekly_scoped" && scoped.count < 4 {
            guard let model = text(((row["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"]).map({ String($0.prefix(40)) }),
                  !scoped.contains(where: { $0.name == model }), let used = number(row["percent"]), used >= 0,
                  let resets = InspectorFormat.date(text(row["resets_at"])) else { continue }
            scoped.append(ClaudeStatus.Limit(name: model, usedPercent: min(used, 100), resetsAt: resets))
        }
        let fetched = number(cache["fetchedAtMs"]).flatMap { $0 > 0 && $0 < 1e14 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
        // A model's own limit is shown beside the plan's windows, never alone.
        return limits.isEmpty ? nil : CachedLimits(limits: limits, fetched: fetched, scoped: scoped)
    }
}

/// Plan windows from Claude Code's own cache, and when it fetched them.
struct CachedLimits: Equatable, Sendable {
    var limits: [ClaudeStatus.Limit]
    var fetched: Date?
    /// The weekly limits per model, by the model's name ("Fable").
    var scoped: [ClaudeStatus.Limit] = []

    /// Of the files a config folder may keep them in, the one Claude Code fetched last: the
    /// folder in use is the one being refreshed. The first wins when none says when.
    // ponytail: with two accounts whose folders share a file's place (CLAUDE_CONFIG_DIR set to
    // ~/.claude beside a default install), the fresher one is shown; read the process's own
    // environment if that ever matters.
    static func newest(_ found: [CachedLimits]) -> CachedLimits? {
        found.enumerated().max { a, b in
            (a.element.fetched ?? .distantPast, -a.offset) < (b.element.fetched ?? .distantPast, -b.offset)
        }?.element
    }
}

func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
/// JSON's true and false arrive as numbers too; they are not amounts.
func number(_ value: Any?) -> Double? {
    (value as? NSNumber).flatMap { $0 === kCFBooleanTrue || $0 === kCFBooleanFalse ? nil : $0.doubleValue }.flatMap { $0.isFinite ? $0 : nil }
}
/// a + b, held at the ends of Int's range instead of stopping the app (counts come from files
/// anything can write).
func saturating(_ a: Int, _ b: Int) -> Int {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b > 0 ? .max : .min) : sum
}
func tokenCount(_ value: Any?) -> Int { number(value).map { Int(min(max($0, 0), 1e15)) } ?? 0 }

// MARK: - Reading a file that grows

/// Reads a file that is only ever appended to (a transcript) a piece at a time: each call
/// returns the complete lines added since the last one. A file that was replaced or got shorter
/// is read again from the start, and the caller is told so it can drop what it built.
final class GrowingFile {
    let path: String
    private var offset: off_t = 0
    private var identity: (dev: dev_t, ino: ino_t)?
    private var partial = Data()
    /// Inside a line longer than `longestLine`: the rest of it is dropped too.
    private var skipping = false
    /// Nothing the panels read is this long (a pasted image or a huge tool result can be).
    static let longestLine = 8 << 20
    /// The file's first line was longer than `longestLine`, so it was dropped: a reader whose file
    /// is described by its first line (Codex's) cannot tell whose the rest is. A later long line is not this.
    private(set) var firstLineDropped = false
    /// A line of the file has ended (or been dropped) since it was read from the start.
    private var sawLine = false

    init(path: String) { self.path = path }

    /// The new complete lines, from at most `budget` bytes of the file (the rest comes next call).
    func read(budget: Int = 32 << 20) -> (lines: [Data], restarted: Bool) {
        // Not following a link, not waiting on a pipe: only a plain file is read.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { return ([], false) }
        defer { close(descriptor) }
        var st = stat()
        guard fstat(descriptor, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return ([], false) }
        var restarted = false
        if identity?.dev != st.st_dev || identity?.ino != st.st_ino || st.st_size < offset {
            restarted = identity != nil
            identity = (st.st_dev, st.st_ino)
            offset = 0
            partial = Data()
            skipping = false
            (firstLineDropped, sawLine) = (false, false)
        }
        let want = Int(min(off_t(budget), st.st_size - offset))
        guard want > 0 else { return ([], restarted) }
        var chunk = Data(count: want)
        let got = chunk.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, want, offset) }
        guard got > 0 else { return ([], restarted) }
        offset += off_t(got)
        chunk.count = got
        var lines: [Data] = []
        let pieces = chunk.split(separator: 10, omittingEmptySubsequences: false)
        for (i, piece) in pieces.enumerated() {
            let last = i == pieces.count - 1
            if skipping {
                if !last { skipping = false } // the over-long line ends here
                continue
            }
            if last {
                // No newline yet: the line is still being written.
                partial.append(contentsOf: piece)
                if partial.count > Self.longestLine { partial = Data(); skipping = true; dropped() }
            } else {
                var line = partial
                partial = Data()
                line.append(contentsOf: piece)
                if line.count > Self.longestLine { dropped() } else if !line.isEmpty { lines.append(line) }
                sawLine = true
            }
        }
        return (lines, restarted)
    }

    private func dropped() {
        if !sawLine { firstLineDropped = true }
        sawLine = true
    }
}

// MARK: - What a transcript says

/// Token counts of API calls. `total` is what Claude Code's own cost record adds up.
struct TokenUsage: Equatable, Sendable {
    var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    var total: Int { saturating(saturating(input, output), saturating(cacheRead, cacheWrite)) }
    /// Input that was not read from the cache.
    var uncachedInput: Int { saturating(input, cacheWrite) }
    static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(input: saturating(a.input, b.input), output: saturating(a.output, b.output),
                   cacheRead: saturating(a.cacheRead, b.cacheRead), cacheWrite: saturating(a.cacheWrite, b.cacheWrite))
    }
    /// Only ever takes away what `+` added (a reply counted again); never below Int.min + 1.
    static func - (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(input: saturating(a.input, -b.input), output: saturating(a.output, -b.output),
                   cacheRead: saturating(a.cacheRead, -b.cacheRead), cacheWrite: saturating(a.cacheWrite, -b.cacheWrite))
    }
    init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input; self.output = output; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite
    }
    init(_ doc: [String: Any]) {
        self.init(input: tokenCount(doc["input_tokens"]), output: tokenCount(doc["output_tokens"]),
                  cacheRead: tokenCount(doc["cache_read_input_tokens"]), cacheWrite: tokenCount(doc["cache_creation_input_tokens"]))
    }
}

/// One thing Claude did: a tool call, with how it went.
struct SessionStep: Identifiable, Equatable, Sendable {
    enum State: Sendable { case running, done, failed }
    let id: String
    var tool: String
    var title: String
    var state: State
    /// The file a Read, Edit or Write call was about, as Claude Code named it (the inspector opens it).
    var path: String? = nil
}

/// An item of Claude's task list (the Task tools, or the older TodoWrite).
struct SessionTask: Identifiable, Equatable, Sendable {
    enum Status: String, Sendable { case pending, inProgress = "in_progress", completed }
    let id: String
    var subject: String
    /// What the task list shows while it is in progress ("Writing the parser").
    var activeForm: String?
    var status: Status
}

struct MCPServerInfo: Identifiable, Equatable, Sendable {
    enum State: Sendable { case connected, pending, failed }
    var id: String { key }
    /// Lower case, every other character "_": the tool names and the instructions spell a server differently.
    var key: String
    var name: String
    var tools = 0
    var calls = 0
    /// The newest call's row time, as Claude Code wrote it (ISO 8601; see `SessionPresentation.date`).
    var lastCall: String?
    var state = State.connected
    static func key(_ name: String) -> String { String(name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" }) }
}

/// Everything read from a session's transcript. Built a row at a time by `add`, on a background queue.
struct SessionSummary: Equatable, Sendable {
    var title: String?
    var lastPrompt: String?
    /// The newest row's time, as written (ISO 8601): how fresh the transcript is.
    var lastEvent: String?
    /// When the user last interrupted (Esc): Claude Code writes "[Request interrupted…" as a user row.
    var lastInterrupt: String?
    /// Of the newest reply.
    var model: String?
    var effort: String?
    var advisorModel: String?
    var ultracode = false
    /// How much the newest API call sent: what fills the context window.
    var contextTokens: Int?
    /// What the first reply since the newest compaction (or of the session) sent: what the current
    /// context starts from (system prompt, tools, memory files, the skills list, the first prompt).
    var startContext: Int?
    /// A compaction happened: the start then holds its summary, not the first prompt.
    var compacted = false
    /// The text lengths (characters) of what Claude Code attached before that reply: memory files,
    /// the skills list, the MCP servers' instructions. Its transcript has no token counts for them.
    var startMemoryChars = 0, startSkillsChars = 0, startMCPChars = 0
    /// Main conversation, per model. Every reply is counted once (Claude Code writes a reply
    /// as several rows that all carry its usage).
    var byModel: [String: TokenUsage] = [:]
    /// The advisor's calls inside replies (they are not in `byModel`).
    var advisor = TokenUsage()
    /// The same per model, as each advisor call names it (turning the advisor off later does not
    /// move its earlier calls under another model).
    var advisorByModel: [String: TokenUsage] = [:]
    /// The main conversation's tokens per skill it was spent for ("" = no skill).
    var bySkill: [String: Int] = [:]
    var byPlugin: [String: Int] = [:]
    /// The same per MCP server, under `MCPServerInfo.key` (attribution writes "claude.ai Slack" where
    /// tool names have claude_ai_Slack).
    var byServer: [String: Int] = [:]
    /// Skills used in the session, and how often.
    var skillsUsed: [String: Int] = [:]
    var skillsAvailable: [String] = []
    var agentTypes: [String] = []
    var mcp: [String: MCPServerInfo] = [:]
    var steps: [SessionStep] = []
    var tasks: [SessionTask] = []
    /// Claude Code's own record, written now and then (it lags behind).
    var recordedCostUSD: Double?
    var linesAdded: Int?
    var linesRemoved: Int?

    static let keptSteps = 60
    /// Tools that are bookkeeping, not steps: the task list shows them.
    static let hiddenTools: Set<String> = ["TaskCreate", "TaskUpdate", "TaskGet", "TaskList", "TodoWrite"]

    var mainUsage: TokenUsage { byModel.values.reduce(TokenUsage(), +) }
    /// Plugins: from skill and agent names ("plugin:skill") and the replies' attribution.
    var plugins: [String] {
        Set(skillsAvailable.compactMap(Self.pluginName) + agentTypes.compactMap(Self.pluginName) + byPlugin.keys.filter { !$0.isEmpty }).sorted()
    }
    static func pluginName(_ name: String) -> String? {
        guard let colon = name.firstIndex(of: ":"), colon != name.startIndex else { return nil }
        return String(name[..<colon])
    }
}

/// Builds a `SessionSummary` from transcript rows. Holds what the summary itself does not show
/// (which replies were counted, which tool call is which).
struct SessionSummaryBuilder {
    private(set) var summary = SessionSummary()
    /// A subagent's own transcript marks every row as a side chain; in the main one those rows
    /// are skipped.
    var countsSideChain = false
    /// Per reply id: what it was counted as, so a later row of the same reply replaces it.
    private var replies: [String: (model: String, main: TokenUsage, advisor: [String: TokenUsage], skill: String, plugin: String, server: String)] = [:]
    private var stepIndex: [String: Int] = [:]
    /// The MCP tools announced per server, so one announced twice counts once.
    private var mcpTools: [String: Set<String>] = [:]
    /// TaskCreate calls waiting for their result, which carries the new task's id.
    private var pendingTasks: [String: (subject: String, activeForm: String?)] = [:]

    mutating func add(line: Data) {
        guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        add(row)
    }

    mutating func add(_ row: [String: Any]) {
        if let stamp = text(row["timestamp"]) { summary.lastEvent = stamp }
        switch row["type"] as? String {
        case "assistant": assistant(row)
        case "user": user(row)
        case "attachment": attachment(row["attachment"] as? [String: Any] ?? [:])
        case "ai-title": if let title = text(row["aiTitle"]) { summary.title = title }
        case "cost-state":
            summary.recordedCostUSD = number(row["totalCostUSD"]) ?? summary.recordedCostUSD
            if row["totalLinesAdded"] != nil { summary.linesAdded = tokenCount(row["totalLinesAdded"]) }
            if row["totalLinesRemoved"] != nil { summary.linesRemoved = tokenCount(row["totalLinesRemoved"]) }
        default: break
        }
    }

    private mutating func assistant(_ row: [String: Any]) {
        if !countsSideChain, row["isSidechain"] as? Bool == true { return }
        let message = row["message"] as? [String: Any] ?? [:]
        if let effort = text(row["effort"]) { summary.effort = effort }
        if let id = text(message["id"]), let usage = message["usage"] as? [String: Any] {
            let model = text(message["model"]) ?? "unknown"
            // "<synthetic>" rows are Claude Code's own placeholders, not API calls.
            if model != "<synthetic>" {
                summary.model = model
                // Every reply made with the advisor on names it; a reply without it was made with it off.
                summary.advisorModel = text(row["advisorModel"])
                countReply(id, model: model, usage: usage, skill: text(row["attributionSkill"]) ?? "", plugin: text(row["attributionPlugin"]) ?? "",
                           server: text(row["attributionMcpServer"]).map(MCPServerInfo.key) ?? "", advisor: text(row["advisorModel"]))
            }
        }
        for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
            guard let id = text(block["id"]), let name = text(block["name"]) else { continue }
            toolUse(id: id, name: name, input: block["input"] as? [String: Any] ?? [:], at: text(row["timestamp"]))
        }
    }

    private mutating func countReply(_ id: String, model: String, usage: [String: Any], skill: String, plugin: String, server: String, advisor advisorName: String?) {
        var main = TokenUsage(), advisor: [String: TokenUsage] = [:], newest: TokenUsage?
        if let iterations = usage["iterations"] as? [[String: Any]], !iterations.isEmpty {
            for part in iterations {
                let used = TokenUsage(part)
                if part["type"] as? String == "advisor_message" {
                    let name = text(part["model"]) ?? advisorName ?? "advisor"
                    advisor[name] = (advisor[name] ?? TokenUsage()) + used
                } else {
                    main = main + used
                    newest = used
                }
            }
        } else {
            main = TokenUsage(usage)
            newest = main
        }
        if let old = replies[id] {
            summary.byModel[old.model] = (summary.byModel[old.model] ?? TokenUsage()) - old.main
            for (name, used) in old.advisor {
                summary.advisor = summary.advisor - used
                summary.advisorByModel[name] = (summary.advisorByModel[name] ?? TokenUsage()) - used
            }
            summary.bySkill[old.skill] = saturating(summary.bySkill[old.skill] ?? 0, -old.main.total)
            summary.byPlugin[old.plugin] = saturating(summary.byPlugin[old.plugin] ?? 0, -old.main.total)
            summary.byServer[old.server] = saturating(summary.byServer[old.server] ?? 0, -old.main.total)
        }
        replies[id] = (model, main, advisor, skill, plugin, server)
        summary.byModel[model] = (summary.byModel[model] ?? TokenUsage()) + main
        for (name, used) in advisor {
            summary.advisor = summary.advisor + used
            summary.advisorByModel[name] = (summary.advisorByModel[name] ?? TokenUsage()) + used
        }
        summary.bySkill[skill] = saturating(summary.bySkill[skill] ?? 0, main.total)
        summary.byPlugin[plugin] = saturating(summary.byPlugin[plugin] ?? 0, main.total)
        summary.byServer[server] = saturating(summary.byServer[server] ?? 0, main.total)
        if let newest {
            summary.contextTokens = newest.input + newest.cacheRead + newest.cacheWrite
            if summary.startContext == nil { summary.startContext = summary.contextTokens }
        }
    }

    private mutating func toolUse(id: String, name: String, input: [String: Any], at stamp: String? = nil) {
        switch name {
        case "Skill": if let skill = text(input["skill"]) { summary.skillsUsed[skill, default: 0] += 1 }
        case "TaskCreate": pendingTasks[id] = (text(input["subject"]) ?? "Task", text(input["activeForm"]))
        case "TaskUpdate": updateTask(input)
        case "TodoWrite":
            summary.tasks = (input["todos"] as? [[String: Any]] ?? []).enumerated().compactMap { i, todo in
                guard let content = text(todo["content"]) else { return nil }
                return SessionTask(id: "todo-\(i)", subject: content, activeForm: text(todo["activeForm"]),
                                   status: text(todo["status"]).flatMap(SessionTask.Status.init) ?? .pending)
            }
        default: break
        }
        if name.hasPrefix("mcp__") {
            let server = name.dropFirst(5).components(separatedBy: "__").first ?? ""
            if !server.isEmpty { self.server(server, prefer: false) { $0.calls += 1; $0.state = .connected; if let stamp { $0.lastCall = stamp } } }
        }
        guard !SessionSummary.hiddenTools.contains(name), stepIndex[id] == nil else { return }
        stepIndex[id] = summary.steps.count
        let file = ["Read", "Edit", "MultiEdit", "Write"].contains(name) ? text(input["file_path"]) : nil
        summary.steps.append(SessionStep(id: id, tool: name, title: Self.title(name, input), state: .running, path: file))
        if summary.steps.count > SessionSummary.keptSteps * 2 {
            summary.steps.removeFirst(summary.steps.count - SessionSummary.keptSteps)
            stepIndex = Dictionary(uniqueKeysWithValues: summary.steps.enumerated().map { ($1.id, $0) })
        }
    }

    private mutating func updateTask(_ input: [String: Any]) {
        guard let id = text(input["taskId"]) ?? text(input["id"]) ?? text(input["task_id"]),
              let i = summary.tasks.firstIndex(where: { $0.id == id }) else { return }
        if text(input["status"]) == "deleted" { summary.tasks.remove(at: i); return }
        if let status = text(input["status"]).flatMap(SessionTask.Status.init) { summary.tasks[i].status = status }
        if let subject = text(input["subject"]) { summary.tasks[i].subject = subject }
        if let form = text(input["activeForm"]) { summary.tasks[i].activeForm = form }
    }

    private mutating func user(_ row: [String: Any]) {
        if !countsSideChain, row["isSidechain"] as? Bool == true { return }
        let message = row["message"] as? [String: Any] ?? [:]
        // The interruption itself, as a plain string or as one of the row's text blocks.
        let said = [text(message["content"])] + (message["content"] as? [[String: Any]] ?? []).map { $0["type"] as? String == "text" ? text($0["text"]) : nil }
        if said.contains(where: { $0?.hasPrefix("[Request interrupted") == true }) { summary.lastInterrupt = text(row["timestamp"]) }
        // A compaction starts the context anew: Claude Code attaches memory, skills and MCP
        // instructions again after it, before its next reply.
        if row["isCompactSummary"] as? Bool == true {
            (summary.startContext, summary.startMemoryChars, summary.startSkillsChars, summary.startMCPChars) = (nil, 0, 0, 0)
            summary.compacted = true
        }
        if row["isMeta"] as? Bool != true, row["isCompactSummary"] as? Bool != true,
           let prompt = text(message["content"]) ?? Self.promptText(message["content"]), Self.isTypedPrompt(prompt) {
            summary.lastPrompt = String(prompt.prefix(300))
        }
        for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_result" {
            guard let id = text(block["tool_use_id"]) else { continue }
            if let task = pendingTasks.removeValue(forKey: id) {
                let result = row["toolUseResult"] as? [String: Any]
                let taskID = text((result?["task"] as? [String: Any])?["id"]) ?? (number((result?["task"] as? [String: Any])?["id"]).flatMap { Int(exactly: $0) }.map { String($0) })
                if let taskID { summary.tasks.append(SessionTask(id: taskID, subject: task.subject, activeForm: task.activeForm, status: .pending)) }
            }
            if let i = stepIndex[id], summary.steps.indices.contains(i), summary.steps[i].id == id {
                summary.steps[i].state = block["is_error"] as? Bool == true ? .failed : .done
            }
        }
    }

    /// Claude Code writes some of its own rows as the user's: a slash command and its output
    /// (`<command-name>…`, `<local-command-stdout>…`), a `!` command (`<bash-input>…`), a task's
    /// report, an interruption. None of them is what the user typed.
    static func isTypedPrompt(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.hasPrefix("[Request interrupted") { return false }
        // Claude Code's known tags, and any text that is one whole <tag>…</tag> element (a tag a newer
        // Claude Code adds). A prompt that only starts with a tag of the user's ("<div> won't center") stays.
        if ownTags.contains(where: { t.hasPrefix("<\($0)>") }) { return false }
        if t.hasPrefix("<"), let close = t.firstIndex(of: ">") {
            let tag = t[t.index(after: t.startIndex)..<close]
            // Claude Code's tags join words with "-" or "_"; a pasted <style>…</style> is the user's own.
            if tag.contains(where: { $0 == "-" || $0 == "_" }), tag.allSatisfy({ $0.isASCII && ($0.isLowercase || $0 == "-" || $0 == "_") }),
               t.hasSuffix("</\(tag)>") { return false }
        }
        return true
    }
    static let ownTags = ["command-name", "command-message", "command-args", "local-command-stdout", "local-command-stderr",
                          "local-command-caveat", "bash-input", "bash-stdout", "bash-stderr", "task-notification", "system-reminder",
                          "user-prompt-submit-hook", "ide_opened_file", "ide_selection"]

    /// A typed prompt arrives as a list of text blocks; tool results are not prompts.
    private static func promptText(_ content: Any?) -> String? {
        guard let blocks = content as? [[String: Any]], !blocks.contains(where: { $0["type"] as? String == "tool_result" }) else { return nil }
        // Each block on its own: an editor puts what is open in front of the prompt.
        let texts = blocks.compactMap { $0["type"] as? String == "text" ? text($0["text"]) : nil }.filter(isTypedPrompt)
        return texts.isEmpty ? nil : texts.joined(separator: " ")
    }

    private mutating func attachment(_ a: [String: Any]) {
        func names(_ key: String) -> [String] { (a[key] as? [Any] ?? []).compactMap { $0 as? String } }
        // What the context starts from: only what is attached before its first reply (a later
        // skills list or MCP change is part of the messages).
        if summary.startContext == nil {
            func chars(_ value: Any?) -> Int { (value as? String)?.unicodeScalars.count ?? 0 }
            switch a["type"] as? String {
            case "instructions": summary.startMemoryChars = (a["files"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }).reduce(summary.startMemoryChars) { saturating($0, chars($1["content"])) }
            case "skill_listing": summary.startSkillsChars = saturating(summary.startSkillsChars, chars(a["content"]))
            case "mcp_instructions_delta": summary.startMCPChars = (a["addedBlocks"] as? [Any] ?? []).reduce(summary.startMCPChars) { saturating($0, chars($1)) }
            default: break
            }
        }
        switch a["type"] as? String {
        case "skill_listing": if !names("names").isEmpty { summary.skillsAvailable = Array(Set(summary.skillsAvailable + names("names"))).sorted() }
        case "invoked_skills":
            // Skills loaded into the conversation (also after a compaction); counted once if never called.
            for skill in (a["skills"] as? [[String: Any]] ?? []).compactMap({ text($0["name"]) }) where summary.skillsUsed[skill] == nil {
                summary.skillsUsed[skill] = 1
            }
        case "agent_listing_delta": summary.agentTypes = Array(Set(summary.agentTypes + names("addedTypes")).subtracting(names("removedTypes"))).sorted()
        case "mcp_instructions_delta":
            for name in names("addedNames") { server(name, prefer: true) { $0.state = .connected } }
            for name in names("removedNames") {
                summary.mcp.removeValue(forKey: MCPServerInfo.key(name))
                mcpTools.removeValue(forKey: MCPServerInfo.key(name))
            }
        case "deferred_tools_delta":
            // The same tools can be announced again (after a compaction, a reconnect): each counts once.
            for tool in names("addedNames") where tool.hasPrefix("mcp__") {
                guard let name = tool.dropFirst(5).components(separatedBy: "__").first, !name.isEmpty else { continue }
                mcpTools[MCPServerInfo.key(name), default: []].insert(tool)
                let count = mcpTools[MCPServerInfo.key(name)]?.count ?? 0
                server(name, prefer: false) { $0.tools = count; $0.state = .connected }
            }
            for tool in names("removedNames") where tool.hasPrefix("mcp__") {
                guard let name = tool.dropFirst(5).components(separatedBy: "__").first else { continue }
                let key = MCPServerInfo.key(name)
                mcpTools[key]?.remove(tool)
                summary.mcp[key]?.tools = mcpTools[key]?.count ?? 0
            }
            for name in names("pendingMcpServers") { server(name, prefer: false) { $0.state = .pending } }
            for name in names("failedMcpServers") { server(name, prefer: false) { $0.state = .failed } }
        case "ultra_effort_enter": summary.ultracode = true
        case "ultra_effort_exit": summary.ultracode = false
        default: break
        }
    }

    /// The server under this name, made if new. The instructions spell its name as the user
    /// configured it ("claude.ai Slack"); tool names squeeze it ("claude_ai_Slack"). `prefer` = this spelling wins.
    private mutating func server(_ name: String, prefer: Bool, _ change: (inout MCPServerInfo) -> Void) {
        let key = MCPServerInfo.key(name)
        var server = summary.mcp[key] ?? MCPServerInfo(key: key, name: name)
        if prefer { server.name = name }
        change(&server)
        summary.mcp[key] = server
    }

    /// What a step is called: the Bash call's own description, a file's name, an agent's task.
    static func title(_ tool: String, _ input: [String: Any]) -> String {
        func file(_ key: String) -> String? { text(input[key]).map { ($0 as NSString).lastPathComponent } }
        let detail: String? = switch tool {
        case "Bash": text(input["description"]) ?? text(input["command"]).map { String($0.prefix(80)) }
        case "Read", "Edit", "Write", "NotebookEdit": file("file_path") ?? file("notebook_path")
        case "Grep", "Glob": text(input["pattern"])
        case "Agent", "Task": text(input["description"])
        case "Skill": text(input["skill"])
        case "WebFetch": text(input["url"]).flatMap { URLComponents(string: $0)?.host }
        case "WebSearch", "ToolSearch": text(input["query"])
        case "Workflow": text(input["name"]) ?? text(input["script"]).flatMap(workflowName)
        default: nil
        }
        let name = tool.hasPrefix("mcp__") ? tool.dropFirst(5).components(separatedBy: "__").joined(separator: " · ") : tool
        return detail.map { "\(name)  \($0)" } ?? name
    }

    /// `name: '…'` in a workflow script's meta block.
    private static func workflowName(_ script: String) -> String? {
        guard let range = script.range(of: #"name:\s*['"]([^'"\n]{1,80})['"]"#, options: .regularExpression) else { return nil }
        let match = script[range]
        return match.drop { $0 != "'" && $0 != "\"" }.dropFirst().dropLast().description
    }
}

// MARK: - Subagents and workflows

/// A subagent the session started (`<session>/subagents/agent-<id>.meta.json` and its transcript).
struct SubagentInfo: Identifiable, Equatable, Sendable {
    let id: String
    var type: String
    var description: String
    var model: String?
    var finished: Bool
    var usage = TokenUsage()
    var started: Date?
    /// When its transcript last changed.
    var updated: Date? = nil
    /// It outlives an interrupt of the main turn: started in the background (meta "requestShape"),
    /// or a workflow's agent, which always is, whatever its meta says.
    var background = false
    /// A workflow's agent that ended with an error (the run's journal says so).
    var failed = false
    /// For a workflow's agent: the run's name, or its id while nothing names it yet.
    var workflow: String? = nil
    var phase: String? = nil
    /// Its workflow run is over: `wf_<id>.json` is written with an end state (not "running", not
    /// unknown) and the run left a journal. An agent that never returned was stopped with it.
    // ponytail: only this session's own workflows/ folder is looked in. Claude Code sometimes
    // keeps a run's file under another session of the project (seen after a resume); such a
    // run's agents read "No activity", not "Stopped". Look in the sibling sessions if that bites.
    var runOver = false
}

/// What a workflow run's journal (`<session>/subagents/workflows/<run>/journal.jsonl`) says about
/// its agents. Their meta files never get a "finished"; Claude Code writes a row here when an
/// agent starts (with its label and phase), and another when it returns or fails.
struct WorkflowJournal: Equatable, Sendable {
    struct Agent: Equatable, Sendable {
        var label: String?
        var phase: String?
        var done = false
        var failed = false
    }
    var agents: [String: Agent] = [:]
    /// Claude Code stops a run at 1000 agents; a journal naming more than this is not one of its own.
    static let most = 2000

    // ponytail: a "result" row longer than GrowingFile.longestLine (8 MB; an agent's whole answer
    // is in it) is skipped with its line, so that agent never reads as done. Read the row's first
    // bytes for its type and id if answers ever get that long.
    mutating func add(line: Data) {
        guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = text(row["agentId"]),
              agents[id] != nil || agents.count < Self.most else { return }
        // The newest row is how it stands: an agent started again is running again, and one that
        // failed after it returned (or the other way round) ended the way the later row says.
        switch text(row["type"]) {
        // The names are shown: cut to what a row can hold, whatever a script called its agents.
        case "started": agents[id] = Agent(label: text(row["label"]).map { String($0.prefix(120)) }, phase: text(row["phase"]).map { String($0.prefix(120)) })
        case "result": (agents[id, default: Agent()].done, agents[id, default: Agent()].failed) = (true, false)
        case "failed": (agents[id, default: Agent()].done, agents[id, default: Agent()].failed) = (false, true)
        default: break
        }
    }
}

/// A workflow run of the session (`<session>/workflows/wf_<id>.json`).
struct WorkflowInfo: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var status: String
    var agents: Int
    var tokens: Int
    var phases: [String]
    var durationMs: Int?
}

/// One look at the session in front of a tab.
struct ClaudeSessionSnapshot: Equatable, Sendable {
    var ref: ClaudeSessionRef
    var summary: SessionSummary
    /// Newest first.
    var subagents: [SubagentInfo] = []
    var workflows: [WorkflowInfo] = []
    /// Every subagent transcript, workflow agents included, per model (advisor calls inside them too).
    var subagentUsage: [String: TokenUsage] = [:]
    /// The plan's windows from Claude Code's own cache, for when its status line reports none here.
    var cachedLimits: CachedLimits? = nil
    /// All subagents together (the Usage panel's share).
    var subagentTotal: Int { subagentUsage.values.reduce(0) { saturating($0, $1.total) } }
    /// Main conversation + its advisor calls + all subagents: what Claude Code's cost record adds up.
    var sessionUsage: TokenUsage { subagentUsage.values.reduce(summary.mainUsage + summary.advisor, +) }
}

/// Reads sessions on its own queue, never the main thread. Keeps a reader per transcript, so a
/// look reads only what was added since the last one. Not thread-safe: used from one queue only.
final class ClaudeSessionReader: @unchecked Sendable {
    private struct Reading { let file: GrowingFile; var builder: SessionSummaryBuilder }
    private var transcripts: [String: Reading] = [:]
    /// Most recently looked at last; the oldest readers go when there are too many.
    private var recent: [String] = []
    private var subagentFiles: [String: Reading] = [:]
    /// Small JSON files read again only when their size or time changes.
    private var documents: [String: (stamp: [Int], doc: [String: Any])] = [:]
    private var journals: [String: (file: GrowingFile, journal: WorkflowJournal)] = [:]
    /// Per config folder. Claude Code rewrites that file many times a minute and it can be
    /// megabytes, so it is read again only after `limitsEvery` seconds.
    private var limits: [String: (read: Date, found: CachedLimits?)] = [:]
    var limitsEvery: TimeInterval = 30
    /// Sessions kept read; the files of the oldest go when there are more. (A test sets fewer.)
    var keptTranscripts = 6
    /// How many subagent readers, JSON documents and journals are held (for the self-test).
    var cachedFiles: (subagents: Int, documents: Int, journals: Int) { (subagentFiles.count, documents.count, journals.count) }

    func snapshot(pids: [pid_t], folders: [URL]) -> ClaudeSessionSnapshot? {
        guard let ref = ClaudeSessions.find(pids: pids, in: folders) else { return nil }
        var snapshot = ClaudeSessionSnapshot(ref: ref, summary: read(ref.transcript.path, main: true).summary)
        // `<project>/<session id>/`, beside the transcript.
        let folder = ref.transcript.deletingPathExtension()
        let subagents = folder.appendingPathComponent("subagents", isDirectory: true)
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: subagents.path)) ?? [] where name.hasPrefix("agent-") && name.hasSuffix(".meta.json") {
            let id = String(name.dropFirst(6).dropLast(10))
            guard let meta = document(subagents.appendingPathComponent(name).path) else { continue }
            let transcript = subagents.appendingPathComponent("agent-\(id).jsonl").path
            let summary = read(transcript, main: false).summary
            snapshot.subagents.append(SubagentInfo(id: id, type: text(meta["agentType"]) ?? "agent", description: text(meta["description"]) ?? "",
                                                   model: text(meta["pickedEffortModel"]) ?? summary.model, finished: meta["finished"] as? Bool == true,
                                                   usage: summary.mainUsage + summary.advisor,
                                                   // Before its transcript exists, its meta file says when it began.
                                                   started: Self.created(transcript) ?? Self.created(subagents.appendingPathComponent(name).path),
                                                   updated: Self.modified(transcript), background: text(meta["requestShape"]) == "background"))
            Self.add(summary, to: &snapshot.subagentUsage)
        }
        let workflows = folder.appendingPathComponent("workflows", isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: workflows.path)) ?? [] where name.hasPrefix("wf_") && name.hasSuffix(".json") {
            guard let doc = document(workflows.appendingPathComponent(name).path, limit: 8 << 20) else { continue }
            // Without its own id, the run is the one its file is named after ("wf_1.json"), as its folder is.
            snapshot.workflows.append(WorkflowInfo(id: text(doc["runId"]) ?? String(name.dropLast(5)), name: text(doc["workflowName"]) ?? "Workflow",
                                                   status: text(doc["status"]) ?? "unknown", agents: tokenCount(doc["agentCount"]),
                                                   tokens: tokenCount(doc["totalTokens"]),
                                                   phases: (doc["phases"] as? [[String: Any]] ?? []).compactMap { text($0["title"]) },
                                                   durationMs: doc["durationMs"] == nil ? nil : tokenCount(doc["durationMs"])))
        }
        snapshot.workflows.sort { $0.id > $1.id }
        // Workflow agents keep their files one folder per run. A run that is still going has no
        // `wf_<id>.json` yet, so its agents are listed from that folder: who they are from each
        // meta file, how they ended from the run's journal. Their tokens count as before.
        let runs = subagents.appendingPathComponent("workflows", isDirectory: true)
        let scripts = (try? fm.contentsOfDirectory(atPath: workflows.appendingPathComponent("scripts").path)) ?? []
        var journalsRead: Set<String> = []
        for run in (try? fm.contentsOfDirectory(atPath: runs.path)) ?? [] {
            let dir = runs.appendingPathComponent(run, isDirectory: true)
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            var summaries: [String: SessionSummary] = [:]
            for name in names where name.hasSuffix(".jsonl") && name != "journal.jsonl" {
                let summary = read(dir.appendingPathComponent(name).path, main: false).summary
                Self.add(summary, to: &snapshot.subagentUsage)
                summaries[name] = summary
            }
            let journaled = names.contains("journal.jsonl")
            let journal = journaled ? self.journal(dir.appendingPathComponent("journal.jsonl").path) : WorkflowJournal()
            journalsRead.insert(dir.appendingPathComponent("journal.jsonl").path)
            // The finished run's own name; while it runs, the name of the script Claude Code saved for it.
            let over = snapshot.workflows.first { $0.id == run }
            let named = over?.name ?? scripts.first { $0.hasSuffix("-\(run).js") }.map { String($0.dropLast(run.count + 4)) }
            for name in names where name.hasPrefix("agent-") && name.hasSuffix(".meta.json") {
                let id = String(name.dropFirst(6).dropLast(10))
                guard let meta = document(dir.appendingPathComponent(name).path) else { continue }
                let transcript = dir.appendingPathComponent("agent-\(id).jsonl").path
                let summary = summaries["agent-\(id).jsonl"], said = journal.agents[id]
                // Always "background": a workflow goes on when the main turn is interrupted. The
                // row is known by its run and its id: two runs may name an agent alike.
                snapshot.subagents.append(SubagentInfo(id: run + "/" + id, type: said?.label ?? text(meta["description"]) ?? "agent", description: "",
                                                       model: text(meta["pickedEffortModel"]) ?? summary?.model, finished: said?.done == true,
                                                       usage: summary.map { $0.mainUsage + $0.advisor } ?? TokenUsage(),
                                                       started: Self.created(transcript) ?? Self.created(dir.appendingPathComponent(name).path),
                                                       updated: Self.modified(transcript), background: true, failed: said?.failed == true,
                                                       workflow: named ?? run, phase: said?.phase ?? text(meta["workflowPhase"]),
                                                       // Claude Code writes that file when a run ends; one that says it still runs is
                                                       // believed. Without a journal nothing says who returned, so nobody is "stopped".
                                                       runOver: journaled && over.map { !["running", "unknown"].contains($0.status) } ?? false))
            }
        }
        // The journal of a run whose folder is gone goes with it.
        journals = journals.filter { !$0.key.hasPrefix(runs.path + "/") || journalsRead.contains($0.key) }
        // Newest first; agents begun in the same second keep one order from look to look.
        snapshot.subagents.sort { ($0.started ?? .distantPast, $0.id) > ($1.started ?? .distantPast, $1.id) }
        // `<config folder>/projects/<project>/<id>.jsonl`
        snapshot.cachedLimits = cachedLimits(for: ref.transcript.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        return snapshot
    }

    /// The journal as far as it is written, reading only what was added since the last look.
    private func journal(_ path: String) -> WorkflowJournal {
        var known = journals[path] ?? (GrowingFile(path: path), WorkflowJournal())
        for _ in 0..<64 {
            let (lines, restarted) = known.file.read()
            if restarted { known.journal = WorkflowJournal() }
            if lines.isEmpty { break }
            for line in lines { known.journal.add(line: line) }
        }
        journals[path] = known
        return known.journal
    }

    private func cachedLimits(for config: URL) -> CachedLimits? {
        let now = Date()
        // A clock set back must not keep an old reading for ever.
        if let known = limits[config.path], (0..<limitsEvery).contains(now.timeIntervalSince(known.read)) { return known.found }
        let found = CachedLimits.newest(ClaudeSessions.accountFiles(for: config).compactMap { boundedFile(at: $0.path, limit: 16 << 20).flatMap(ClaudeSessions.cachedLimits) })
        limits[config.path] = (now, found)
        return found
    }

    private static func add(_ summary: SessionSummary, to usage: inout [String: TokenUsage]) {
        for (model, used) in summary.byModel { usage[model] = (usage[model] ?? TokenUsage()) + used }
        for (model, used) in summary.advisorByModel { usage[model] = (usage[model] ?? TokenUsage()) + used }
    }

    /// Everything added to the file since the last look, read to its end.
    private func read(_ path: String, main: Bool) -> SessionSummaryBuilder {
        var reading = (main ? transcripts[path] : subagentFiles[path])
            ?? Reading(file: GrowingFile(path: path), builder: { var b = SessionSummaryBuilder(); b.countsSideChain = !main; return b }())
        for _ in 0..<64 { // 64 × 32 MB: a transcript of any size Claude Code keeps
            let (lines, restarted) = reading.file.read()
            if restarted { reading.builder = SessionSummaryBuilder(); reading.builder.countsSideChain = !main }
            if lines.isEmpty { break }
            for line in lines { reading.builder.add(line: line) }
        }
        if main {
            transcripts[path] = reading
            recent.removeAll { $0 == path }
            recent.append(path)
            while recent.count > keptTranscripts {
                let old = recent.removeFirst()
                transcripts.removeValue(forKey: old)
                // Its subagents' transcripts and its JSON files live in `<transcript>/` beside it.
                let folder = String(old.dropLast(".jsonl".count)) + "/"
                subagentFiles = subagentFiles.filter { !$0.key.hasPrefix(folder) }
                documents = documents.filter { !$0.key.hasPrefix(folder) }
                journals = journals.filter { !$0.key.hasPrefix(folder) }
            }
        } else {
            subagentFiles[path] = reading
        }
        return reading.builder
    }

    private func document(_ path: String, limit: Int = 64 * 1024) -> [String: Any]? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let stamp = [Int(st.st_size), Int(st.st_mtimespec.tv_sec), Int(st.st_mtimespec.tv_nsec)]
        if let known = documents[path], known.stamp == stamp { return known.doc }
        guard let data = boundedFile(at: path, limit: limit, followLinks: false),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        documents[path] = (stamp, doc)
        return doc
    }

    private static func modified(_ path: String) -> Date? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    private static func created(_ path: String) -> Date? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec))
    }
}

/// Keeps the newest look at the Claude Code session, or else the Codex, in front of the focused
/// tab. The app asks again on a timer and when the focus moves; the reading happens on a background queue.
@MainActor
final class ClaudeSessionMonitor {
    /// Claude Code's folders to look in. A test run sets its own.
    var folders: [URL]
    private(set) var snapshot: ClaudeSessionSnapshot?
    /// The Codex in front of the tab, looked for only when no Claude Code session is there (Claude
    /// Code runs its Codex plugin's codex as its own child, in the same job).
    private(set) var codex: CodexSnapshot?
    /// Another AI tool known only by its process, with nothing read from it. No such tool is
    /// detected yet, so this stays nil.
    private(set) var detected: AIProvider?
    /// Whether to look for AI tools other than Claude Code. A measurement run does not.
    var readsOtherTools = true
    /// What the caller said the look was for (the focused tab), so a look made for a tab that has
    /// lost the focus since is not shown for the new one.
    private(set) var key: UUID?
    /// The snapshot or the Codex look changed (another session, or the same one moved on).
    var onChange: (() -> Void)?
    private let queue = DispatchQueue(label: "com.amaraa87.termspace.claude-sessions", qos: .utility)
    private let reader = ClaudeSessionReader()
    private let codexReader = CodexSessionReader()
    private var reading = false
    private var askedAgain: (pids: [pid_t], key: UUID?)?

    init(folders: [URL]) { self.folders = folders }

    /// Looks at the session run by one of these processes (the job in front of the focused tab).
    /// One look at a time; a request during it is served after it, with the newest processes.
    func refresh(pids: [pid_t], key: UUID? = nil) {
        if reading { askedAgain = (pids, key); return }
        reading = true
        let reader = reader, codexReader = codexReader, folders = folders, others = readsOtherTools
        queue.async {
            let found = reader.snapshot(pids: pids, folders: folders)
            let codex = found == nil && others ? codexReader.snapshot(pids: pids) : nil
            Task { @MainActor [weak self] in self?.finish(found, codex, key: key) }
        }
    }

    private func finish(_ found: ClaudeSessionSnapshot?, _ codex: CodexSnapshot?, key: UUID?) {
        reading = false
        if found != snapshot || codex != self.codex || key != self.key {
            snapshot = found
            self.codex = codex
            self.key = key
            onChange?()
        }
        if let again = askedAgain {
            askedAgain = nil
            refresh(pids: again.pids, key: again.key)
        }
    }
}

// MARK: - Checks

extension ClaudeSessions {
    /// The newest row of the fixture's transcript, written only up to `fixtureCut` (still being written).
    static let fixtureLateRow = #"{"type": "assistant", "message": {"id": "m6", "model": "claude-opus-5-5", "usage": {"output_tokens": 1000}, "content": []}}"#
    static let fixtureCut = 40
    static let fixtureSession = "11111111-2222-3333-4444-555555555555"

    /// Writes a Claude Code folder with one session, run by this process, in `root`. Returns the folder.
    @discardableResult
    static func writeFixture(_ root: URL) -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        func write(_ text: String, _ path: String) {
            let url = root.appendingPathComponent(path)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        let config = root.appendingPathComponent("config", isDirectory: true)
        let id = fixtureSession, pid = getpid()
        let started = Int(Date().timeIntervalSince1970 * 1000)
        write(#"{"pid": \#(pid), "sessionId": "\#(id)", "cwd": "/tmp/x y", "startedAt": \#(started), "name": "x-y", "status": "busy", "futureKey": [1]}"#,
              "config/sessions/\(pid).json")
        let rows = [
            #"{"type": "attachment", "attachment": {"type": "skill_listing", "names": ["plugin-a:one", "two"], "skillCount": 2}}"#,
            #"{"type": "attachment", "attachment": {"type": "agent_listing_delta", "addedTypes": ["Explore", "plugin-b:runner"], "removedTypes": []}}"#,
            #"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "addedNames": ["mcp__srv_x__get", "mcp__srv_x__put", "mcp__claude_ai_Thing__q", "WebFetch"], "removedNames": [], "pendingMcpServers": ["late one"], "failedMcpServers": ["broken one"]}}"#,
            #"{"type": "attachment", "attachment": {"type": "mcp_instructions_delta", "addedNames": ["srv-x", "claude.ai Thing"], "removedNames": []}}"#,
            #"{"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "<ide_opened_file>The user opened /a/b.swift</ide_opened_file>"}, {"type": "text", "text": "fix the bug please"}]}}"#,
            // Claude Code's own rows written as the user's: not prompts.
            #"{"type": "user", "isCompactSummary": true, "message": {"role": "user", "content": "This session is being continued from a previous conversation"}}"#,
            // What the context starts from after it: 540, 270 and 135 characters of memory, skills and MCP instructions.
            #"{"type": "attachment", "attachment": {"type": "instructions", "files": [{"path": "/a/CLAUDE.md", "type": "User", "content": "\#(String(repeating: "m", count: 500))"}, {"path": "/b/CLAUDE.md", "type": "Project", "content": "\#(String(repeating: "é", count: 40))"}]}}"#,
            #"{"type": "attachment", "attachment": {"type": "skill_listing", "content": "\#(String(repeating: "s", count: 270))", "names": []}}"#,
            #"{"type": "attachment", "attachment": {"type": "mcp_instructions_delta", "addedNames": [], "addedBlocks": ["\#(String(repeating: "i", count: 100))", "\#(String(repeating: "j", count: 35))"], "removedNames": []}}"#,
            #"{"type": "user", "message": {"role": "user", "content": "<command-name>/clear</command-name>"}}"#,
            #"{"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]}}"#,
            // The same tools announced again, and the server that was still connecting arrives.
            #"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "addedNames": ["mcp__srv_x__get", "mcp__srv_x__put", "mcp__late_one__x"], "removedNames": [], "pendingMcpServers": [], "failedMcpServers": []}}"#,
            #"{"type": "assistant", "effort": "high", "advisorModel": "claude-fable-5-2", "message": {"id": "m1", "model": "claude-opus-5-5", "usage": {"input_tokens": 10, "output_tokens": 100, "iterations": [{"type": "message", "input_tokens": 10, "output_tokens": 100, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 50}, {"type": "advisor_message", "model": "claude-fable-5-2", "input_tokens": 500, "output_tokens": 20}]}, "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "make test", "description": "Run tests"}}]}}"#,
            #"{"type": "assistant", "advisorModel": "claude-fable-5-2", "message": {"id": "m1", "model": "claude-opus-5-5", "usage": {"input_tokens": 10, "output_tokens": 100, "iterations": [{"type": "message", "input_tokens": 10, "output_tokens": 100, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 50}, {"type": "advisor_message", "model": "claude-fable-5-2", "input_tokens": 500, "output_tokens": 20}]}, "content": [{"type": "tool_use", "id": "t2", "name": "Read", "input": {"file_path": "/a/b/c.swift"}}]}}"#,
            #"{"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}, {"type": "tool_result", "tool_use_id": "t2", "is_error": true, "content": "no"}]}}"#,
            #"{"type": "assistant", "advisorModel": "claude-fable-5-2", "attributionSkill": "plugin-a:one", "attributionPlugin": "plugin-a", "message": {"id": "m2", "model": "claude-opus-5-5", "usage": {"input_tokens": 1, "output_tokens": 7, "cache_read_input_tokens": 2000, "cache_creation_input_tokens": 0}, "content": [{"type": "tool_use", "id": "t3", "name": "Skill", "input": {"skill": "plugin-a:one"}}, {"type": "tool_use", "id": "t4", "name": "TaskCreate", "input": {"subject": "Write parser", "activeForm": "Writing parser"}}, {"type": "tool_use", "id": "t5", "name": "mcp__srv_x__get", "input": {}}]}}"#,
            #"{"type": "user", "toolUseResult": {"task": {"id": "1", "subject": "Write parser"}}, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t3"}, {"type": "tool_result", "tool_use_id": "t4"}, {"type": "tool_result", "tool_use_id": "t5"}]}}"#,
            #"{"type": "assistant", "advisorModel": "claude-fable-5-2", "message": {"id": "m3", "model": "claude-opus-5-5", "usage": {"iterations": [{"type": "message", "input_tokens": 2, "output_tokens": 3, "cache_read_input_tokens": 3000, "cache_creation_input_tokens": 10}]}, "content": [{"type": "tool_use", "id": "t6", "name": "TaskUpdate", "input": {"taskId": "1", "status": "in_progress"}}, {"type": "tool_use", "id": "t7", "name": "Agent", "input": {"description": "Find files", "subagent_type": "Explore"}}, {"type": "tool_use", "id": "t8", "name": "TaskCreate", "input": {"subject": "Huge id"}}]}}"#,
            // A task id no whole number can hold: no task, and no crash.
            #"{"type": "user", "toolUseResult": {"task": {"id": 1e30}}, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t8"}]}}"#,
            #"{"type": "assistant", "message": {"id": "m4", "model": "<synthetic>", "usage": {"input_tokens": 0, "output_tokens": 0}, "content": []}}"#,
            #"{"type": "assistant", "isSidechain": true, "message": {"id": "m5", "model": "claude-opus-5-5", "usage": {"output_tokens": 999}, "content": []}}"#,
            #"{"type": "attachment", "attachment": {"type": "invoked_skills", "skills": [{"name": "two", "path": "x"}, {"name": "plugin-a:one", "path": "y"}]}}"#,
            #"{"type": "attachment", "attachment": {"type": "ultra_effort_enter", "reminderType": "full"}}"#,
            #"{"type": "ai-title", "aiTitle": "Fix the bug"}"#,
            "not json at all",
            "[1, 2, 3]",
        ]
        let late = fixtureLateRow
        let cut = late.index(late.startIndex, offsetBy: fixtureCut)
        // The newest row is still being written: no newline yet.
        write(rows.joined(separator: "\n") + "\n" + late[..<cut], "config/projects/-tmp-x-y/\(id).jsonl")
        let sub = "config/projects/-tmp-x-y/\(id)/subagents"
        write(#"{"agentType": "Explore", "description": "Find files", "finished": false, "pickedEffortModel": "claude-haiku-5-5", "requestShape": "background"}"#, "\(sub)/agent-a1.meta.json")
        let subRow = #"{"type": "assistant", "isSidechain": true, "message": {"id": "s1", "model": "claude-haiku-5-5", "usage": {"input_tokens": 1, "output_tokens": 40, "cache_read_input_tokens": 100, "cache_creation_input_tokens": 5}, "content": []}}"#
        write(subRow + "\n" + subRow + "\n", "\(sub)/agent-a1.jsonl")
        write(#"{"type": "assistant", "isSidechain": true, "message": {"id": "w1", "model": "claude-opus-5-5", "usage": {"output_tokens": 60}, "content": []}}"# + "\n", "\(sub)/workflows/wf_1/agent-w1.jsonl")
        // (No "runId" in it: the run is then the one its file is named after.)
        write(#"{"workflowName": "audit", "status": "completed", "agentCount": 3, "totalTokens": 1234, "phases": [{"title": "Audit"}, {"title": "Verify"}], "durationMs": 5000}"#,
              "config/projects/-tmp-x-y/\(id)/workflows/wf_1.json")
        // A run whose file says it is still running (and that has a journal): its agent is not stopped.
        write(#"{"runId": "wf_3", "workflowName": "live", "status": "running"}"#, "config/projects/-tmp-x-y/\(id)/workflows/wf_3.json")
        write(#"{"agentType": "workflow-subagent", "description": "live:one"}"#, "\(sub)/workflows/wf_3/agent-w5.meta.json")
        write(#"{"type": "started", "agentId": "w5", "label": "live:one"}"# + "\n", "\(sub)/workflows/wf_3/journal.jsonl")
        // A finished run's agents (one never returned: stopped with its run), and a run still going
        // (no wf_2.json yet): one agent working, one back, one that failed before it wrote anything.
        // Both runs call an agent "w2". Lines that are no journal rows are skipped.
        write(#"{"agentType": "workflow-subagent", "description": "audit:files"}"#, "\(sub)/workflows/wf_1/agent-w1.meta.json")
        write(#"{"agentType": "workflow-subagent", "description": "audit:late"}"#, "\(sub)/workflows/wf_1/agent-w2.meta.json")
        write(#"{"type": "launched"}"# + "\n" + #"{"type": "started", "agentId": "w1", "label": "audit:files"}"# + "\n" + #"{"type": "result", "agentId": "w1", "result": "ok"}"# + "\n"
              + #"{"type": "started", "agentId": "w2", "label": "audit:late"}"# + "\n", "\(sub)/workflows/wf_1/journal.jsonl")
        for (agent, label, phase) in [("w2", "review:bugs", "Review"), ("w3", "verify:a.swift", "Verify"), ("w4", "review:perf", "Review")] {
            write(#"{"agentType": "workflow-subagent", "description": "\#(label)", "workflowPhase": "\#(phase)", "requestShape": "foreground"}"#, "\(sub)/workflows/wf_2/agent-\(agent).meta.json")
        }
        write(#"{"type": "assistant", "isSidechain": true, "message": {"id": "w2", "model": "claude-opus-5-5", "usage": {"output_tokens": 30}, "content": []}}"# + "\n", "\(sub)/workflows/wf_2/agent-w2.jsonl")
        write(#"{"type": "assistant", "isSidechain": true, "message": {"id": "w3", "model": "claude-haiku-5-5", "usage": {"output_tokens": 10}, "content": []}}"# + "\n", "\(sub)/workflows/wf_2/agent-w3.jsonl")
        write([#"{"type": "launched"}"#, #"{"type": "started", "agentId": "w2", "label": "review:bugs", "phase": "Review"}"#,
               #"{"type": "started", "agentId": "w3", "label": "verify:a.swift", "phase": "Verify"}"#, "not json", #"{"type": "result", "result": "nobody's"}"#,
               #"{"type": "result", "agentId": "w3", "result": "fine"}"#, #"{"type": "started", "agentId": "w4", "label": "review:perf", "phase": "Review"}"#,
               #"{"type": "failed", "agentId": "w4"}"#].joined(separator: "\n") + "\n", "\(sub)/workflows/wf_2/journal.jsonl")
        write("export const meta = {}", "config/projects/-tmp-x-y/\(id)/workflows/scripts/review-changes-wf_2.js")
        // Claude Code's own file for this config folder, with the plan windows it last fetched:
        // a weekly one that is open, a 5-hour one it did not get.
        let resets = ISO8601DateFormatter().string(from: Date().addingTimeInterval(4 * 86_400))
        write(#"{"oauthAccount": {"accountUuid": "acct-1"}, "cachedUsageUtilization": {"accountUuid": "acct-1", "fetchedAtMs": \#(started - 60_000), "utilization": {"five_hour": null, "seven_day": {"utilization": 98, "resets_at": "\#(resets)"}, "limits": [{"kind": "weekly_all", "percent": 98, "resets_at": "\#(resets)"}, {"kind": "weekly_scoped", "percent": 40, "resets_at": "\#(resets)", "scope": {"model": {"display_name": "Fable"}}}]}}}"#,
              "config/.claude.json")
        // A finished run that left no journal: nothing says its agent returned or not.
        write(#"{"runId": "wf_4", "workflowName": "bare", "status": "completed"}"#, "config/projects/-tmp-x-y/\(id)/workflows/wf_4.json")
        write(#"{"agentType": "workflow-subagent", "description": "bare:one"}"#, "\(sub)/workflows/wf_4/agent-w6.meta.json")
        return config
    }

    /// Builds a Claude Code folder in `tmp` by hand (the real key names, made-up content) and
    /// reads it back. Never looks at the user's own Claude Code folders. Empty = all good.
    static func selfCheck(in tmp: URL) -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        let fm = FileManager.default
        let root = tmp.appendingPathComponent("claude-session-check", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        func write(_ text: String, _ path: String) {
            let url = root.appendingPathComponent(path)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        let config = writeFixture(root)
        let id = fixtureSession, pid = getpid()
        let started = Int(Date().timeIntervalSince1970 * 1000)
        let late = fixtureLateRow
        let cut = late.index(late.startIndex, offsetBy: fixtureCut)

        // Finding it.
        let ref = find(pids: [999_999, pid], in: [root.appendingPathComponent("nothing"), config])
        expect(ref?.sessionID == id && ref?.directory == "/tmp/x y" && ref?.name == "x-y" && ref?.state == "busy"
               && ref?.transcript.lastPathComponent == "\(id).jsonl", "the session is found from the process and its folder: \(String(describing: ref))")
        expect(session(pid: pid, in: config, processStart: Date().addingTimeInterval(60)) == nil,
               "a session file older than the process with its number belongs to an earlier process")
        write(#"{"pid": 1, "sessionId": "\#(id)", "cwd": "/tmp/x y"}"#, "config/sessions/7.json")
        expect(session(pid: 7, in: config) == nil, "a session file about another process is not used")
        // The link leads to a file that would be right for process 8, so only not following it keeps it out.
        write(#"{"pid": 8, "sessionId": "\#(id)", "cwd": "/tmp/x y", "startedAt": \#(started)}"#, "config/sessions/elsewhere.json")
        let linked = (try? fm.createSymbolicLink(atPath: config.appendingPathComponent("sessions/8.json").path,
                                                 withDestinationPath: config.appendingPathComponent("sessions/elsewhere.json").path)) != nil
        expect(linked && session(pid: 8, in: config) == nil, "a link is not followed")
        expect(transcript(id: "99999999-2222-3333-4444-555555555555", directory: "/tmp/new", in: config).path
                == config.appendingPathComponent("projects/-tmp-new/99999999-2222-3333-4444-555555555555.jsonl").path,
               "a session that has written nothing yet is shown at once, its transcript where it will appear")
        write(#"{"pid": 9, "sessionId": "99999999-2222-3333-4444-555555555555", "cwd": "/tmp/new", "startedAt": \#(started)}"#, "config/sessions/9.json")
        expect(session(pid: 9, in: config)?.transcript.lastPathComponent == "99999999-2222-3333-4444-555555555555.jsonl",
               "a session file whose transcript does not exist yet still names the session")
        expect(SessionSummaryBuilder.isTypedPrompt("<div> won't center") && !SessionSummaryBuilder.isTypedPrompt("<command-name>/clear</command-name>")
               && !SessionSummaryBuilder.isTypedPrompt("<user-memory-input>keep it short</user-memory-input>")
               && SessionSummaryBuilder.isTypedPrompt("<template>x</template> renders twice, why?")
               && SessionSummaryBuilder.isTypedPrompt("<style>a { color: red }</style>")
               && !SessionSummaryBuilder.isTypedPrompt("<local-command-stdout>ok</local-command-stdout>") && !SessionSummaryBuilder.isTypedPrompt("[Request interrupted by user]"),
               "only Claude Code's own rows are not prompts; a prompt that starts with a tag of the user's is one")
        // A server removed, its tools removed, back with fewer tools; a connecting server whose tool gets called.
        var servers = SessionSummaryBuilder()
        for row in [#"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "addedNames": ["mcp__s__a", "mcp__s__b"], "pendingMcpServers": ["p"]}}"#,
                    #"{"type": "attachment", "attachment": {"type": "mcp_instructions_delta", "removedNames": ["s"]}}"#,
                    #"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "removedNames": ["mcp__s__a", "mcp__s__b"]}}"#,
                    #"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "addedNames": ["mcp__s__c"]}}"#,
                    #"{"type": "assistant", "message": {"id": "x", "model": "m", "content": [{"type": "tool_use", "id": "u", "name": "mcp__p__go", "input": {}}]}}"#,
                    // Removed with no word about its tools, then back with one.
                    #"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "addedNames": ["mcp__t__a", "mcp__t__b"]}}"#,
                    #"{"type": "attachment", "attachment": {"type": "mcp_instructions_delta", "removedNames": ["t"]}}"#,
                    #"{"type": "attachment", "attachment": {"type": "deferred_tools_delta", "addedNames": ["mcp__t__c"]}}"#] {
            servers.add(line: Data(row.utf8))
        }
        expect(servers.summary.mcp["s"]?.tools == 1 && servers.summary.mcp["t"]?.tools == 1 && servers.summary.mcp["p"]?.state == .connected && servers.summary.mcp["p"]?.calls == 1,
               "MCP: a server back with fewer tools counts only those; a call means connected: \(servers.summary.mcp.values.map { "\($0.key) \($0.tools) \($0.state)" })")
        // A reply spent for an MCP server, written as two rows: its tokens count once, under the server's key.
        var attributed = SessionSummaryBuilder()
        for row in [#"{"type": "assistant", "attributionMcpServer": "claude.ai Slack", "message": {"id": "r1", "model": "m", "usage": {"input_tokens": 1000, "output_tokens": 4000}, "content": []}}"#,
                    #"{"type": "assistant", "attributionMcpServer": "claude.ai Slack", "message": {"id": "r1", "model": "m", "usage": {"input_tokens": 1000, "output_tokens": 4000}, "content": []}}"#,
                    #"{"type": "assistant", "message": {"id": "r2", "model": "m", "usage": {"output_tokens": 7}, "content": []}}"#,
                    // A later row of a reply naming another server moves its tokens there.
                    #"{"type": "assistant", "attributionMcpServer": "GitHub", "message": {"id": "r3", "model": "m", "usage": {"output_tokens": 300}, "content": []}}"#,
                    #"{"type": "assistant", "attributionMcpServer": "Linear", "message": {"id": "r3", "model": "m", "usage": {"output_tokens": 300}, "content": []}}"#] {
            attributed.add(line: Data(row.utf8))
        }
        expect(attributed.summary.byServer == [MCPServerInfo.key("claude.ai Slack"): 5000, "": 7, "github": 0, "linear": 300],
               "tokens go to the MCP server they were spent for, once: \(attributed.summary.byServer)")
        try? fm.moveItem(at: config.appendingPathComponent("projects/-tmp-x-y"), to: config.appendingPathComponent("projects/-tmp-x-y-1234abcd"))
        expect(transcript(id: id, directory: "/tmp/x y", in: config).deletingLastPathComponent().lastPathComponent == "-tmp-x-y-1234abcd",
               "a project folder named otherwise (a shortened name) is found by searching")
        try? fm.moveItem(at: config.appendingPathComponent("projects/-tmp-x-y-1234abcd"), to: config.appendingPathComponent("projects/-tmp-x-y"))

        // Reading it.
        let reader = ClaudeSessionReader()
        guard let snap = reader.snapshot(pids: [pid], folders: [config]) else { return failed + ["the reader found no session"] }
        let s = snap.summary
        expect(s.byModel == ["claude-opus-5-5": TokenUsage(input: 13, output: 110, cacheRead: 6000, cacheWrite: 60)],
               "every reply is counted once, side chains and placeholders not at all: \(s.byModel)")
        expect(s.advisor == TokenUsage(input: 500, output: 20), "the advisor's calls are counted apart: \(s.advisor)")
        expect(s.contextTokens == 3012, "the context is what the newest call sent: \(String(describing: s.contextTokens))")
        expect(s.bySkill == ["plugin-a:one": 2008, "": 4175] && s.byPlugin["plugin-a"] == 2008, "tokens go to the skill they were spent for: \(s.bySkill)")
        expect(s.model == "claude-opus-5-5" && s.effort == "high" && s.advisorModel == "claude-fable-5-2" && s.ultracode
               && s.title == "Fix the bug" && s.lastPrompt == "fix the bug please", "model, effort, advisor, ultracode, title and prompt are read")
        expect(s.steps.map(\.title) == ["Bash  Run tests", "Read  c.swift", "Skill  plugin-a:one", "srv_x · get", "Agent  Find files"]
               && s.steps.map(\.state) == [.done, .failed, .done, .done, .running], "steps: \(s.steps.map { "\($0.title)=\($0.state)" })")
        expect(s.tasks == [SessionTask(id: "1", subject: "Write parser", activeForm: "Writing parser", status: .inProgress)], "the task list: \(s.tasks)")
        expect(s.skillsUsed == ["plugin-a:one": 1, "two": 1] && s.skillsAvailable == ["plugin-a:one", "two"] && s.plugins == ["plugin-a", "plugin-b"],
               "skills used and available, and plugins: \(s.skillsUsed) \(s.plugins)")
        expect(s.mcp["srv_x"] == MCPServerInfo(key: "srv_x", name: "srv-x", tools: 2, calls: 1, state: .connected)
               && s.mcp["claude_ai_thing"]?.name == "claude.ai Thing" && s.mcp["broken_one"]?.state == .failed
               && s.mcp["late_one"]?.state == .connected && s.mcp["late_one"]?.tools == 1 && s.mcp.count == 4,
               "MCP servers: \(s.mcp.values.map { "\($0.name) \($0.tools) \($0.calls) \($0.state)" })")
        let own = snap.subagents.filter { $0.workflow == nil }
        expect(own == [SubagentInfo(id: "a1", type: "Explore", description: "Find files", model: "claude-haiku-5-5", finished: false,
                                    usage: TokenUsage(input: 1, output: 40, cacheRead: 100, cacheWrite: 5), started: own.first?.started,
                                    updated: own.first?.updated, background: true)],
               "a subagent with its own tokens: \(own)")
        // A workflow's agents are listed while their run is going, each with how it ended.
        let flow = snap.subagents.filter { $0.workflow != nil }.sorted { $0.id < $1.id }
            .map { "\($0.id) \($0.type) | \($0.workflow ?? "") \($0.phase ?? "-") | \($0.finished) \($0.failed) \($0.background) \($0.runOver) \($0.started != nil) | \($0.usage.total) \($0.model ?? "-")" }
        expect(flow == ["wf_1/w1 audit:files | audit - | true false true true true | 60 claude-opus-5-5", "wf_1/w2 audit:late | audit - | false false true true true | 0 -",
                        "wf_2/w2 review:bugs | review-changes Review | false false true false true | 30 claude-opus-5-5",
                        "wf_2/w3 verify:a.swift | review-changes Verify | true false true false true | 10 claude-haiku-5-5",
                        "wf_2/w4 review:perf | review-changes Review | false true true false true | 0 -", "wf_3/w5 live:one | live - | false false true false true | 0 -", "wf_4/w6 bare:one | bare - | false false true false true | 0 -"],
               "a workflow's agents, from each run's folder and journal, each known by run and id, with a start time before a transcript exists: \(flow)")
        expect(snap.subagents.map(\.id) == snap.subagents.sorted { ($0.started ?? .distantPast, $0.id) > ($1.started ?? .distantPast, $1.id) }.map(\.id)
               && Set(snap.subagents.map(\.id)).count == 8, "newest first, one order for agents begun in the same second: \(snap.subagents.map(\.id))")
        // The journal's own rules: the newest row decides, and a file naming agents without end is cut off.
        var rules = WorkflowJournal()
        func say(_ type: String, _ agent: String) { rules.add(line: Data(#"{"type": "\#(type)", "agentId": "\#(agent)", "label": "l"}"#.utf8)) }
        for (type, agent) in [("started", "a"), ("result", "a"), ("failed", "a"), ("started", "b"), ("failed", "b"), ("result", "b"), ("started", "c"), ("failed", "c"), ("started", "c"), ("result", "d")] { say(type, agent) }
        expect(["a", "b", "c", "d"].map { "\(rules.agents[$0]?.done == true) \(rules.agents[$0]?.failed == true)" } == ["false true", "true false", "false false", "true false"],
               "the newest journal row decides how an agent stands: \(rules.agents)")
        for i in 0..<(WorkflowJournal.most + 50) { say("started", "n\(i)") }
        say("failed", "n0")
        say("failed", "late")
        expect(rules.agents.count == WorkflowJournal.most && rules.agents["n0"]?.failed == true && rules.agents["late"] == nil, "a journal keeps a bounded number of agents: \(rules.agents.count)")
        expect(snap.cachedLimits?.limits.map { "\($0.name) \(Int($0.usedPercent))" } == ["Weekly 98"] && snap.cachedLimits?.fetched != nil
               && (snap.cachedLimits?.limits.first?.resetsAt ?? .distantPast) > Date(),
               "the plan windows Claude Code cached, the missing one left out: \(String(describing: snap.cachedLimits))")
        expect(snap.cachedLimits?.scoped.map { "\($0.name) \(Int($0.usedPercent))" } == ["Fable 40"], "a model's own weekly limit, and not the plan's row again: \(String(describing: snap.cachedLimits?.scoped))")
        // What the current context starts from: the first reply after the compaction, and only what was attached before it.
        expect(s.startContext == 1060 && (s.startMemoryChars, s.startSkillsChars, s.startMCPChars) == (540, 270, 135),
               "the session start: \(String(describing: s.startContext)) \(s.startMemoryChars) \(s.startSkillsChars) \(s.startMCPChars)")
        // A sequence, as the reader goes: replies, a compaction, the attachments again, replies.
        var start = SessionSummaryBuilder()
        func row(_ json: String) { start.add(line: Data(json.utf8)) }
        func reply(_ id: String, _ context: Int, model: String = "m", side: Bool = false) {
            row(#"{"type": "assistant", "isSidechain": \#(side), "message": {"id": "\#(id)", "model": "\#(model)", "usage": {"input_tokens": \#(context)}, "content": []}}"#)
        }
        func said() -> String { "\(start.summary.startContext ?? -1) \(start.summary.startMemoryChars) \(start.summary.startSkillsChars) \(start.summary.startMCPChars) \(start.summary.compacted)" }
        row(#"{"type": "attachment", "attachment": {"type": "skill_listing", "content": "abcd"}}"#)
        reply("x", 9, model: "<synthetic>")
        reply("y", 7, side: true)
        let beforeAny = said()
        reply("r1", 100)
        reply("r1", 150) // the same reply written again
        row(#"{"type": "attachment", "attachment": {"type": "skill_listing", "content": "later"}}"#)
        reply("r2", 300)
        let afterReplies = said()
        row(#"{"type": "user", "isCompactSummary": true, "message": {"role": "user", "content": "continued"}}"#)
        let compacted = said()
        row(#"{"type": "attachment", "attachment": {"type": "mcp_instructions_delta", "addedBlocks": ["ab", 5, "c"]}}"#)
        row(#"{"type": "attachment", "attachment": {"type": "instructions", "files": [{"content": "xyz"}, null, {"content": 3}, {"content": "e\u0301\ud83d\ude80"}]}}"#)
        reply("r3", 40)
        reply("r4", 90)
        expect([beforeAny, afterReplies, compacted, said()] == ["-1 0 4 0 false", "100 0 4 0 false", "-1 0 0 0 true", "40 6 0 3 true"],
               "the session start moves only with a compaction, placeholders and side chains are no start, a file that is no object loses no other, text counted in Unicode scalars (a combining accent, an emoji): \([beforeAny, afterReplies, compacted, said()])")
        func cached(_ json: String) -> String { cachedLimits(Data(json.utf8)).map { $0.limits.map { "\($0.name) \($0.usedPercent)" }.joined(separator: ", ") } ?? "none" }
        func scoped(_ rows: String, windows: String = #""seven_day": {"utilization": 5, "resets_at": "2026-11-17T02:59:59Z"}, "#) -> String {
            let json = #"{"oauthAccount": {"accountUuid": "A"}, "cachedUsageUtilization": {"accountUuid": "A", "utilization": {\#(windows)"limits": [\#(rows)]}}}"#
            return cachedLimits(Data(json.utf8)).map { $0.scoped.map { "\($0.name) \($0.usedPercent)" }.joined(separator: ", ") } ?? "none"
        }
        func model(_ name: String, _ percent: String = "30", resets: String = #", "resets_at": "2026-11-17T02:59:59.249964+00:00""#, kind: String = "weekly_scoped") -> String {
            #"{"kind": "\#(kind)", "percent": \#(percent)\#(resets), "scope": {"model": {"display_name": "\#(name)"}}}"#
        }
        let longName = String(repeating: "L", count: 60)
        expect(scoped(["null", model("Fable"), model("Fable", "50"), model("Opus", "250"), model("Haiku", "-1"), model("Sonnet", "true"), model("NoReset", resets: ""),
                       model("Plan", kind: "weekly_all"), #"{"kind": "weekly_scoped", "percent": 3, "resets_at": "2026-11-17T02:59:59Z"}"#, model(""), model(longName), model("Fifth"), model("Sixth")].joined(separator: ", "))
               == "Fable 30.0, Opus 100.0, \(String(repeating: "L", count: 40)) 30.0, Fifth 30.0"
               && scoped(model("Fable"), windows: "") == "none" && scoped("") == "",
               "a model's weekly limit: once each, a row that is no object skipped, a reset time and a number required, its name cut short, four at most, never alone")
        // `windows` as the cache of account A, in a file where `signedIn` (JSON, or nothing) is signed in.
        func file(_ windows: String, signedIn: String = #""oauthAccount": {"accountUuid": "A"}, "#, owner: String = #""accountUuid": "A", "#) -> String {
            "{\(signedIn)\"cachedUsageUtilization\": {\(owner)\"utilization\": \(windows)}}"
        }
        let weekly = #"{"seven_day": {"utilization": 5, "resets_at": "2026-11-17T02:59:59Z"}}"#
        expect(cached(file(#"{"five_hour": {"utilization": 26.5, "resets_at": "2026-11-12T09:00:00.123456+00:00"}, "seven_day": {"utilization": 250, "resets_at": "2026-11-17T02:59:59Z"}}"#))
               == "5-hour window 26.5, Weekly 100.0", "both windows, a percentage held at 100")
        expect(cached(file(#"{"five_hour": {"utilization": true, "resets_at": "2026-11-12T09:00:00Z"}, "seven_day": {"utilization": 5}, "x": 1}"#)) == "none"
               && cached(file(#"{"seven_day": {"utilization": -1, "resets_at": "2026-11-17T02:59:59Z"}}"#)) == "none"
               && cached("[]") == "none" && cached(#"{"oauthAccount": {"accountUuid": "A"}, "cachedUsageUtilization": 5}"#) == "none",
               "a window without a number or without a reset time is not shown, and another shape is not ours")
        expect(cached(file(weekly)) == "Weekly 5.0" && cached(file(weekly, owner: #""accountUuid": "B", "#)) == "none"
               && cached(file(weekly, signedIn: "")) == "none" && cached(file(weekly, owner: "")) == "none"
               && cached(file(weekly, signedIn: #""oauthAccount": {}, "#)) == "none",
               "only figures fetched for the account signed in now: not another's, not after a sign-out, not a cache that names nobody")
        let week = [ClaudeStatus.Limit(name: "Weekly", usedPercent: 1, resetsAt: nil)]
        func pick(_ found: [CachedLimits]) -> String { CachedLimits.newest(found).map { "\($0.fetched.map { Int($0.timeIntervalSince1970) } ?? -1)" } ?? "none" }
        expect(pick([CachedLimits(limits: week, fetched: Date(timeIntervalSince1970: 5)), CachedLimits(limits: week, fetched: Date(timeIntervalSince1970: 9))]) == "9"
               && pick([CachedLimits(limits: week, fetched: Date(timeIntervalSince1970: 9)), CachedLimits(limits: week, fetched: nil)]) == "9"
               && pick([CachedLimits(limits: week, fetched: nil), CachedLimits(limits: [], fetched: nil)]) == "-1" && CachedLimits.newest([CachedLimits(limits: week, fetched: nil), CachedLimits(limits: [], fetched: nil)])?.limits.count == 1
               && pick([]) == "none", "of two files, the one Claude Code fetched last; the first when neither says")
        expect(accountFiles(for: URL(fileURLWithPath: "/Users/x/.claude")).map(\.path) == ["/Users/x/.claude.json", "/Users/x/.claude/.claude.json"]
               && accountFiles(for: URL(fileURLWithPath: "/Users/x/.claude-2")).map(\.path) == ["/Users/x/.claude-2/.claude.json"], "where Claude Code keeps that file")
        expect(snap.workflows == [WorkflowInfo(id: "wf_4", name: "bare", status: "completed", agents: 0, tokens: 0, phases: [], durationMs: nil),
                                  WorkflowInfo(id: "wf_3", name: "live", status: "running", agents: 0, tokens: 0, phases: [], durationMs: nil),
                                  WorkflowInfo(id: "wf_1", name: "audit", status: "completed", agents: 3, tokens: 1234, phases: ["Audit", "Verify"], durationMs: 5000)],
               "workflow runs, one known by its file's name: \(snap.workflows)")
        expect(snap.sessionUsage.total == 6949, "the session's total adds main, advisor and all subagents: \(snap.sessionUsage.total)")
        var huge = snap
        huge.subagentUsage = ["a": TokenUsage(output: .max), "b": TokenUsage(output: .max)]
        expect(huge.subagentTotal == .max && TokenUsage(input: .max, cacheWrite: .max).uncachedInput == .max, "the panel's own sums stop at the end of the range too")
        expect(saturating(.max, 1) == .max && saturating(.min, -1) == .min && saturating(2, 3) == 5
               && (TokenUsage(output: .max) + TokenUsage(output: 1)).output == .max && TokenUsage(input: .max, output: .max).total == .max,
               "sums of counts stop at the end of the range instead of stopping the app")

        // Only the newest sessions stay read, and their subagents' files go with them.
        let small = ClaudeSessionReader()
        small.keptTranscripts = 1
        _ = small.snapshot(pids: [pid], folders: [config])
        let firstFiles = small.cachedFiles
        _ = small.snapshot(pids: [pid], folders: [writeFixture(root.appendingPathComponent("second", isDirectory: true))])
        expect(firstFiles == (4, 11, 3) && small.cachedFiles == (4, 11, 3), "an older session's files are let go: \(firstFiles) then \(small.cachedFiles)")

        // The row that was being written is counted once it is whole; nothing is counted twice.
        if let handle = FileHandle(forWritingAtPath: config.appendingPathComponent("projects/-tmp-x-y/\(id).jsonl").path) {
            handle.seekToEndOfFile()
            handle.write(Data((late[cut...] + "\n").utf8))
            handle.closeFile()
        }
        let again = reader.snapshot(pids: [pid], folders: [config])
        expect(again?.summary.byModel["claude-opus-5-5"]?.output == 1110 && again?.summary.startContext == 1060 && again?.sessionUsage.total == 7949 && again?.summary.advisorModel == nil
               && again?.summary.advisorByModel == ["claude-fable-5-2": TokenUsage(input: 500, output: 20)],
               "a row finished later is read then, the rest is not read twice: \(String(describing: again?.summary.byModel))")

        // The run goes on: its journal gets a row, and the agent that was working is back; the
        // others stay as they ended. Claude Code's file of plan windows changes too, but that one
        // is read again only now and then.
        if let handle = FileHandle(forWritingAtPath: config.appendingPathComponent("projects/-tmp-x-y/\(id)/subagents/workflows/wf_2/journal.jsonl").path) {
            handle.seekToEndOfFile()
            handle.write(Data((#"{"type": "result", "agentId": "w2", "result": "done"}"# + "\n").utf8))
            handle.closeFile()
        }
        write(#"{"oauthAccount": {"accountUuid": "acct-1"}, "cachedUsageUtilization": {"accountUuid": "acct-1", "utilization": {"seven_day": {"utilization": 50, "resets_at": "2099-01-01T00:00:00Z"}}}}"#, "config/.claude.json")
        let later = reader.snapshot(pids: [pid], folders: [config])
        let ended = (later?.subagents ?? []).filter { $0.workflow != nil }.sorted { $0.id < $1.id }.map { "\($0.id) \($0.finished) \($0.failed)" }
        expect(ended == ["wf_1/w1 true false", "wf_1/w2 false false", "wf_2/w2 true false", "wf_2/w3 true false", "wf_2/w4 false true", "wf_3/w5 false false", "wf_4/w6 false false"],
               "an agent that returns later is done then: \(ended)")
        expect(later?.cachedLimits?.limits.first?.usedPercent == 98, "the plan windows are not read again within half a minute: \(String(describing: later?.cachedLimits))")
        reader.limitsEvery = 0
        let reread = reader.snapshot(pids: [pid], folders: [config])?.cachedLimits
        expect(reread?.limits.first?.usedPercent == 50 && reread?.fetched == nil, "and are read again after it: \(String(describing: reread))")

        // A journal written anew (shorter than what was read) is read from its start: what the
        // old one said about the run's agents is dropped with it.
        write(#"{"type": "started", "agentId": "w2", "label": "again", "phase": "Redo"}"# + "\n", "config/projects/-tmp-x-y/\(id)/subagents/workflows/wf_2/journal.jsonl")
        let anew = (reader.snapshot(pids: [pid], folders: [config])?.subagents ?? []).filter { $0.workflow == "review-changes" }.sorted { $0.id < $1.id }
            .map { "\($0.id) \($0.type) \($0.phase ?? "-") \($0.finished) \($0.failed)" }
        expect(anew == ["wf_2/w2 again Redo false false", "wf_2/w3 verify:a.swift Verify false false", "wf_2/w4 review:perf Review false false"], "a journal that was replaced: \(anew)")
        // A run whose folder is removed takes its journal out of what is kept.
        let keptJournals = reader.cachedFiles.journals
        try? fm.removeItem(at: config.appendingPathComponent("projects/-tmp-x-y/\(id)/subagents/workflows/wf_1"))
        _ = reader.snapshot(pids: [pid], folders: [config])
        expect(keptJournals == 3 && reader.cachedFiles.journals == 2, "a removed run's journal is let go: \(keptJournals) then \(reader.cachedFiles.journals)")

        // A line far too long to be anything shown is skipped whole; a replaced file is read anew.
        let growing = root.appendingPathComponent("growing.jsonl").path
        // Read 1 MB at a time: the first long line ends in the read where it passes the limit,
        // the second passes it three reads before its end arrives.
        let long = String(repeating: "x", count: GrowingFile.longestLine)
        write("a\n" + long + "0123456789\n" + long + String(repeating: "y", count: 3 << 20) + "\nb\nc", "growing.jsonl")
        let file = GrowingFile(path: growing)
        let first = file.read(budget: 1 << 20)
        var rest: [Data] = []
        for _ in 0..<40 { rest += file.read(budget: 1 << 20).lines }
        expect(first.lines == [Data("a".utf8)] && rest == [Data("b".utf8)] && !file.firstLineDropped, "an over-long line is skipped across reads (not the first): \(rest.map { $0.count })")
        write("new\n", "growing.jsonl")
        let replaced = file.read()
        expect(replaced.restarted && replaced.lines == [Data("new".utf8)], "a file that got shorter is read from its start")
        // A first line over the limit, still being written, then ended in the same read as the next
        // (each write extends the last): said so, and sticky across reads; once the file got shorter
        // and is read from its start, it is not. Ended within one read, the same.
        let head = GrowingFile(path: root.appendingPathComponent("head.jsonl").path)
        write(long + "z", "head.jsonl")
        let unended = (head.read().lines, head.firstLineDropped)
        write(long + "z0\nnext\n", "head.jsonl")
        let endedLong = (head.read().lines, head.firstLineDropped)
        let quiet = head.read()
        let sticky = head.firstLineDropped
        write("new\n", "head.jsonl")
        let fresh = head.read()
        let other = GrowingFile(path: root.appendingPathComponent("whole.jsonl").path)
        write(long + "z\nnext\n", "whole.jsonl")
        let whole = (other.read().lines, other.firstLineDropped)
        expect(unended.0.isEmpty && unended.1 && endedLong.0 == [Data("next".utf8)] && endedLong.1 && quiet.lines.isEmpty && sticky
               && fresh.restarted && fresh.lines == [Data("new".utf8)] && !head.firstLineDropped && whole.0 == [Data("next".utf8)] && whole.1,
               "a first line over the limit is said to be dropped, until the file starts again: \(unended.1) \(endedLong.1) \(sticky) \(head.firstLineDropped) \(whole.1)")
        return failed
    }
}
