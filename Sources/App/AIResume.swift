import Foundation

// Resuming the Claude Code or Codex session a tab had, after a crash, a restart or a quit. The app
// notes each local tab's session (its id and two folders) with the tab in layouts.json, and when the
// tab comes back it types the command that resumes it at the tab's first prompt. It never presses
// Return: going back into a session is the user's own key. Nothing of the agents' own folders is
// ever written, and no argument, environment or conversation text is read or kept (a process's
// arguments can hold secrets, so the look below never reads them).

/// The AI session a tab had, kept with it in layouts.json. Nothing secret: a program, an id, the
/// session's own folder and its config folder.
struct SavedAISession: Codable, Equatable, Sendable {
    var version = 1
    enum Tool: String, Codable, Sendable { case claude, codex }
    var tool: Tool
    /// A UUID, checked when it is found and again when it is read back (`AIResume.isValid`).
    var id: String
    /// The session's own folder (Claude Code's `sessions/<pid>.json` cwd, Codex's `session_meta` cwd).
    var directory: String
    /// CLAUDE_CONFIG_DIR or CODEX_HOME; nil for the default (~/.claude, ~/.codex).
    var config: String?
}

enum AIResume {
    /// Whether Codex sessions are offered at all. The one switch for the Codex half: false and no
    /// Codex session is noted, and none saved earlier is typed (`isValid` refuses it). For the
    /// case where `codex resume <id>` turns out to ask something or send anything by itself.
    nonisolated static let resumesCodex = true

    /// The programs typed. Only the self-test points these at stand-ins (as `SSH.path`).
    @MainActor static var claude = "claude", codex = "codex"

    /// What may be typed. The id must be a UUID as Claude Code and Codex write it (hex digits in
    /// groups of 8-4-4-4-12), since it is typed without quotes. Folders must be absolute and free
    /// of control characters (a line feed would run the line, and in a non-UTF-8 shell a C1 code
    /// can act as a key) and of "\", which fish reads as an escape inside single quotes. Spelled
    /// out, with no CharacterSet (see `SSH.isValid`: that broke in the Release build).
    nonisolated static func isValid(_ s: SavedAISession) -> Bool {
        let id = Array(s.id.unicodeScalars)
        func hex(_ c: Unicode.Scalar) -> Bool { (0x30...0x39).contains(c.value) || (0x41...0x46).contains(c.value) || (0x61...0x66).contains(c.value) }
        guard s.version == 1, s.tool != .codex || resumesCodex, id.count == 36,
              id.indices.allSatisfy({ [8, 13, 18, 23].contains($0) ? id[$0] == "-" : hex(id[$0]) }) else { return false }
        func plain(_ path: String) -> Bool {
            path.hasPrefix("/") && path.unicodeScalars.allSatisfy { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) && $0 != "\\" }
        }
        return plain(s.directory) && (s.config.map(plain) ?? true)
    }

    /// The line typed into a restored tab's shell, or nil for a session that is not valid.
    /// `tabFolder`: where that shell starts. It `cd`s to the session's own folder when that exists
    /// and the shell starts elsewhere (or in home, its folder being gone); when the session's
    /// folder is gone there is no `cd`: Claude Code then finds the id from any folder, and Codex asks.
    nonisolated static func line(for s: SavedAISession, tabFolder: String?, claude: String, codex: String, exists: (String) -> Bool) -> String? {
        guard isValid(s) else { return nil }
        let program = s.tool == .claude ? claude : codex
        // The plain name in the app, so the shell's own PATH finds it; a stand-in's path is quoted.
        let word = program == "claude" || program == "codex" ? program : shellQuoted(program)
        let variable = s.tool == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"
        // An assignment before the name (zsh, bash, fish 3.1 and later), so a `claude` that is an
        // alias or a function is found too: `env` looks on PATH only.
        let env = s.config.map { "\(variable)=\(shellQuoted($0)) " } ?? ""
        let cd = exists(s.directory) && tabFolder != s.directory ? "cd \(shellQuoted(s.directory)) && " : ""
        return cd + env + word + (s.tool == .claude ? " --resume " : " resume ") + s.id
    }

    /// What a tab keeps after a look: a session found wins. With none found, a restored session
    /// whose resume line is still on offer stays saved, and so does one whose process still runs
    /// (`stillRunning`: a look can miss it for a moment, a file half written); anything else goes.
    nonisolated static func next(saved: SavedAISession?, found: SavedAISession?, offered: Bool, stillRunning: Bool) -> SavedAISession? {
        found ?? (offered || stillRunning ? saved : nil)
    }

    /// Off the main thread: the session in front of one tab (`pids`: its job). Claude Code first;
    /// a Claude Code there that has written no conversation yet offers nothing (its Codex plugin's
    /// codex would be its own child). Else the one Codex session the job writes. With the process
    /// it was found in; `session` nil: a session is there but cannot be resumed (yet), as after
    /// /clear, which a look that saw nothing must not be taken for.
    nonisolated static func find(pids: [pid_t], claudeFolders: [URL], home: URL) -> (session: SavedAISession?, pid: pid_t)? {
        if let ref = ClaudeSessions.find(pids: pids, in: claudeFolders) { return (claudeSession(ref, home: home), ref.pid) }
        // Each session file's first row is read once per look.
        var metas: [String: [String: Any]?] = [:]
        func meta(_ path: String) -> [String: Any]? {
            if let known = metas[path] { return known }
            let read = CodexSessions.firstMeta(path: path)
            metas[path] = read
            return read
        }
        // A file whose first row is no description is not hidden as a subagent's: it is then
        // the one found, and offers nothing below.
        let isSubagent = { (path: String) in meta(path).map(CodexSessions.isSubagent(meta:)) ?? false }
        // No process's arguments are read, so a Claude Code beside the Codex is told by its program
        // alone (its native one, or Homebrew's), not by the script an npm install runs in node.
        // ponytail: an npm Claude Code whose config folder is not in `claudeFolders` (so `ClaudeSessions.find`
        // misses it) and whose Codex plugin writes a session offers that Codex session; typed, never run.
        let noArguments = { (_: pid_t) in [String]() }
        let job = CodexSessions.find(pids: pids, isSubagent: isSubagent, arguments: noArguments)
        let each = pids.prefix(64).map { CodexSessions.find(pids: [$0], isSubagent: isSubagent, arguments: noArguments) }
        guard let rollout = codexRollout(job: job, processes: each),
              let pid = each.compactMap({ $0 }).first(where: { $0.rollout?.path == rollout.path })?.pid else { return nil }
        return (codexSession(rollout: rollout, meta: meta(rollout.path), home: home), pid)
    }

    /// The Claude Code session to keep: the conversation must be on disk (a session that has
    /// written nothing yet cannot be resumed). Its config folder is the transcript's, three levels
    /// up (`<config>/projects/<folder>/<id>.jsonl`), and nil when that is `~/.claude`.
    nonisolated static func claudeSession(_ ref: ClaudeSessionRef, home: URL) -> SavedAISession? {
        guard ClaudeSessions.isPlainFile(ref.transcript.path) else { return nil }
        let folder = (0..<3).reduce(ref.transcript) { url, _ in url.deletingLastPathComponent() }.path
        let session = SavedAISession(tool: .claude, id: ref.sessionID, directory: ref.directory,
                                     config: folder == home.appendingPathComponent(".claude").path ? nil : folder)
        return isValid(session) ? session : nil
    }

    /// The session file a tab's job writes, when it is beyond doubt the tab's one session: the job's
    /// Codex runs on its own (not beside a Claude Code, whose plugin runs a codex as its child),
    /// no process writes several, and all the processes that write one write the same file. Two
    /// processes writing two sessions are as ambiguous as one writing two: better nothing than
    /// the wrong session.
    nonisolated static func codexRollout(job: CodexSessionRef?, processes: [CodexSessionRef?]) -> URL? {
        guard let job, !job.besideClaude, !processes.contains(where: { $0?.ambiguous == true }) else { return nil }
        let files = Set(processes.compactMap { $0?.rollout?.path })
        return files.count == 1 ? files.first.map { URL(fileURLWithPath: $0) } : nil
    }

    /// The Codex session to keep, from its file's first row (`meta`, nil when that row is no
    /// description): not a subagent's thread, with its id and folder. CODEX_HOME is where the file
    /// lies (`CodexSessions.home(of:)`), nil when that is `~/.codex`.
    nonisolated static func codexSession(rollout: URL, meta: [String: Any]?, home: URL) -> SavedAISession? {
        guard let meta, !CodexSessions.isSubagent(meta: meta), let id = text(meta["id"]), let cwd = text(meta["cwd"]) else { return nil }
        let codexHome = CodexSessions.home(of: rollout).path
        let session = SavedAISession(tool: .codex, id: id, directory: cwd, config: codexHome == home.appendingPathComponent(".codex").path ? nil : codexHome)
        return isValid(session) ? session : nil
    }

    /// The quit question's last sentence, for the tabs whose sessions are saved; nil for none.
    nonisolated static func quitNote(tabs: Int) -> String? {
        tabs == 0 ? nil : tabs == 1 ? "The Claude Code or Codex session in one tab can be resumed when Termspace opens again."
            : "The Claude Code or Codex sessions in \(tabs) tabs can be resumed when Termspace opens again."
    }

    /// One shell word, whatever is in it.
    nonisolated static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Checks

extension AIResume {
    /// The lines, what is refused, the keep rule, how a tab's session is found and saved, and the
    /// quoting run through real shells. Everything it writes stays under `dir`. Returns the failures.
    static func selfCheck(in dir: URL) -> [String] {
        var fails: [String] = []
        let fm = FileManager.default, root = dir.appendingPathComponent("ai-resume")
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let id = "11111111-2222-3333-4444-555555555555", codexID = "01a1ce65-0000-7000-8000-000000000001"
        func claude(_ dir: String, _ config: String? = nil) -> SavedAISession { SavedAISession(tool: .claude, id: id, directory: dir, config: config) }
        func line(_ s: SavedAISession, from tab: String?, gone: Set<String> = [], program: String = "claude") -> String? {
            Self.line(for: s, tabFolder: tab, claude: program, codex: "codex", exists: { !gone.contains($0) })
        }

        let rows: [(String, String?, String?)] = [
            ("in its own folder", line(claude("/p"), from: "/p"), "claude --resume \(id)"),
            ("in another folder, another account", line(claude("/a/it's ai", "/u/.claude-2"), from: "/p"),
             "cd '/a/it'\\''s ai' && CLAUDE_CONFIG_DIR='/u/.claude-2' claude --resume \(id)"),
            ("its folder gone", line(claude("/p"), from: "/p", gone: ["/p"]), "claude --resume \(id)"),
            ("its folder gone, the tab's elsewhere", line(claude("/p"), from: "/q", gone: ["/p"]), "claude --resume \(id)"),
            ("the tab's folder gone (the shell is in home)", line(claude("/p"), from: "/gone", gone: ["/gone"]), "cd '/p' && claude --resume \(id)"),
            // With the Codex half switched off (`resumesCodex`), no Codex line at all.
            ("Codex with its own home", line(SavedAISession(tool: .codex, id: codexID, directory: "/p", config: "/h/codex home"), from: "/q"),
             resumesCodex ? "cd '/p' && CODEX_HOME='/h/codex home' codex resume \(codexID)" : nil),
            ("a stand-in program is quoted", line(claude("/p"), from: "/p", program: "/t/fake claude"), "'/t/fake claude' --resume \(id)"),
            ("shell words in folders stay inside the quotes", line(claude("/a/$(id) `id`; b", "/c/x'$HOME"), from: "/p"),
             "cd '/a/$(id) `id`; b' && CLAUDE_CONFIG_DIR='/c/x'\\''$HOME' claude --resume \(id)"),
        ]
        for (name, got, want) in rows where got != want { fails.append("line \(name): \(got ?? "nil"), want \(want ?? "nil")") }

        var refused: [(String, SavedAISession)] = [
            ("an id with a command", SavedAISession(tool: .claude, id: "1111; rm -rf ~", directory: "/p")),
            ("a 37-letter id", SavedAISession(tool: .claude, id: id + "5", directory: "/p")),
            ("an id that is no UUID", SavedAISession(tool: .claude, id: "../x", directory: "/p")),
            ("no id", SavedAISession(tool: .claude, id: "", directory: "/p")),
            ("a UUID in braces", SavedAISession(tool: .claude, id: "{1111111-2222-3333-4444-555555555555", directory: "/p")),
            ("an id with its dashes moved", SavedAISession(tool: .claude, id: "1111111122223333444455555555555-----", directory: "/p")),
            ("an id with a letter past f", SavedAISession(tool: .claude, id: "1111111g-2222-3333-4444-555555555555", directory: "/p")),
            ("an id ending in ;", SavedAISession(tool: .claude, id: "11111111-2222-3333-4444-55555555555;", directory: "/p")),
            ("a relative folder", claude("p")),
            ("a line feed in the folder", claude("/a\nb")),
            ("a carriage return in the folder", claude("/a\rb")),
            ("a bell in the config folder", claude("/p", "/a\u{7}")),
            ("an escape in the config folder", claude("/p", "/a\u{1B}[A")),
            ("delete in the folder", claude("/a\u{7F}")),
            ("a C1 code in the folder", claude("/a\u{85}b")),
            ("a backslash in the folder", claude("/a\\'b")),
            ("a relative config folder", claude("/p", "u/.claude-2")),
        ]
        var future = claude("/p")
        future.version = 2
        refused.append(("version 2", future))
        for (name, s) in refused where isValid(s) || line(s, from: "/q") != nil { fails.append("not refused: \(name)") }
        if !isValid(claude("/a/日本語 フォルダ")) || isValid(SavedAISession(tool: .codex, id: "01A1CE65-0000-7000-8000-00000000000F", directory: "/p")) != resumesCodex {
            fails.append("a folder with non-ASCII letters, or an id in capitals, is refused")
        }

        let x = claude("/x"), y = claude("/y")
        for (saved, found, offered, same, want) in [(nil, x, false, false, x), (x, nil, false, false, nil), (x, nil, true, false, x), (x, y, true, false, y),
                                                    (x, nil, false, true, x), (x, y, false, true, y)] as [(SavedAISession?, SavedAISession?, Bool, Bool, SavedAISession?)]
        where next(saved: saved, found: found, offered: offered, stillRunning: same) != want {
            fails.append("keep rule: saved \(saved?.directory ?? "nil") found \(found?.directory ?? "nil") offered \(offered) still running \(same) gives \(next(saved: saved, found: found, offered: offered, stillRunning: same)?.directory ?? "nil")")
        }

        // A bad or future `ai` drops only itself.
        let decoder = JSONDecoder()
        let bad = try? decoder.decode(SavedTab.self, from: Data(#"{"title":"t","ai":{"tool":"gemini","id":5}}"#.utf8))
        let none = try? decoder.decode(SavedTab.self, from: Data(#"{"title":"t"}"#.utf8))
        let tab = SavedTab(title: "t", directory: "/p", ssh: nil, ai: claude("/p", "/u/.claude-2"))
        let back = (try? JSONEncoder().encode(tab)).flatMap { try? decoder.decode(SavedTab.self, from: $0) }
        if bad?.title != "t" || bad?.ai != nil || none == nil || none?.ai != nil || back != tab {
            fails.append("a tab's ai decodes: bad=\(bad.map { "\($0)" } ?? "nil") none=\(none.map { "\($0)" } ?? "nil") roundTrip=\(back == tab)")
        }
        // The same inside a whole file, as the encoder writes it: it still loads, and is not moved aside.
        let file = root.appendingPathComponent("layouts.json")
        let layout = SavedLayout(workspaces: [SavedWorkspace(name: "w", root: .group(tabs: [tab], selected: 0))])
        let written = LayoutFile.encode(layout).map { String(decoding: $0, as: UTF8.self).replacingOccurrences(of: #""tool" : "claude""#, with: #""tool" : "gemini""#) }
        try? Data((written ?? "").utf8).write(to: file)
        let loaded = LayoutFile.load(file)
        if written?.contains("gemini") != true || loaded == nil || fm.fileExists(atPath: file.path + ".unreadable") {
            fails.append("a layout file with a bad ai: corrupted=\(written?.contains("gemini") == true) loaded=\(loaded != nil) movedAside=\(fm.fileExists(atPath: file.path + ".unreadable"))")
        } else if case .group(let tabs, _) = loaded?.workspaces.first?.root, tabs.first?.title != "t" || tabs.first?.ai != nil {
            fails.append("a layout file with a bad ai keeps the tab without it: \(tabs)")
        }

        // Where a session's config folder is kept, and when it is the default.
        let home = root.appendingPathComponent("home", isDirectory: true)
        func transcript(in config: String) -> URL {
            let url = home.appendingPathComponent(config).appendingPathComponent("projects/-p/\(id).jsonl")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("{}\n".utf8).write(to: url)
            return url
        }
        func ref(_ transcript: URL) -> ClaudeSessionRef { ClaudeSessionRef(pid: 1, sessionID: id, directory: "/p", transcript: transcript) }
        let main = claudeSession(ref(transcript(in: ".claude")), home: home), second = claudeSession(ref(transcript(in: ".claude-2")), home: home)
        let unwritten = claudeSession(ref(home.appendingPathComponent(".claude/projects/-p/\(codexID).jsonl")), home: home)
        if main != claude("/p") || second != claude("/p", home.appendingPathComponent(".claude-2").path) || unwritten != nil {
            fails.append("a Claude Code session's config: ~/.claude=\(main?.config ?? "-") ~/.claude-2=\(second?.config ?? "-") unwritten=\(unwritten != nil)")
        }
        func rollout(in codexHome: String, rows: [String]) -> URL {
            let url = home.appendingPathComponent(codexHome).appendingPathComponent("sessions/2026/11/12/rollout-2026-11-12T10-00-00-\(codexID).jsonl")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data((rows.joined(separator: "\n") + "\n").utf8).write(to: url)
            return url
        }
        let meta = CodexSessions.fixtureRow(0, "session_meta", #"{"id":"\#(codexID)","cwd":"/p","source":"cli"}"#)
        let turn = CodexSessions.fixtureRow(1, "turn_context", #"{"cwd":"/p","model":"gpt-x"}"#)
        let own = rollout(in: ".codex", rows: [meta, turn]), other = rollout(in: "codex home", rows: [meta])
        let late = rollout(in: "late", rows: [turn, meta])
        let sub = rollout(in: "sub", rows: [CodexSessions.fixtureRow(0, "session_meta", #"{"id":"\#(codexID)","cwd":"/p","source":{"subagent":"x"}}"#)])
        let codexMain = codexSession(rollout: own, meta: CodexSessions.firstMeta(path: own.path), home: home)
        let codexOther = codexSession(rollout: other, meta: CodexSessions.firstMeta(path: other.path), home: home)
        let codexWant = resumesCodex ? SavedAISession(tool: .codex, id: codexID, directory: "/p") : nil
        if codexMain != codexWant || codexOther?.config != (resumesCodex ? home.appendingPathComponent("codex home").path : nil) {
            fails.append("a Codex session's home: ~/.codex=\(codexMain.map { "\($0)" } ?? "nil") other=\(codexOther?.config ?? "nil")")
        }
        // Only the first row describes the file: one that starts with another row offers nothing.
        if CodexSessions.firstMeta(path: late.path) != nil || codexSession(rollout: late, meta: CodexSessions.firstMeta(path: late.path), home: home) != nil {
            fails.append("a Codex file whose first row is not its session_meta is still offered")
        }
        if codexSession(rollout: sub, meta: CodexSessions.firstMeta(path: sub.path), home: home) != nil || CodexSessions.isSubagent(path: sub.path) != true {
            fails.append("a subagent thread's file is offered")
        }

        // Which session file is the tab's: one, beyond doubt.
        let a = URL(fileURLWithPath: "/s/a.jsonl"), b = URL(fileURLWithPath: "/s/b.jsonl")
        func process(_ file: URL?, ambiguous: Bool = false, besideClaude: Bool = false) -> CodexSessionRef {
            CodexSessionRef(pid: 1, started: nil, rollout: file, ambiguous: ambiguous, besideClaude: besideClaude)
        }
        let offers: [(String, CodexSessionRef?, [CodexSessionRef?], URL?)] = [
            ("one process writing one file", process(a), [process(a), nil], a),
            ("two processes writing the same file", process(a), [process(a), process(a)], a),
            ("two processes each writing a session", process(a), [process(a), process(b)], nil),
            ("a process writing two", process(nil, ambiguous: true), [process(nil, ambiguous: true)], nil),
            ("a later process writing two", process(a), [process(a), process(nil, ambiguous: true)], nil),
            ("a Codex beside a Claude Code", process(a, besideClaude: true), [process(a)], nil),
            ("a codex with no file yet", process(nil), [process(nil)], nil),
            ("no Codex", nil, [nil], nil),
        ]
        for (name, job, each, want) in offers where codexRollout(job: job, processes: each) != want {
            fails.append("Codex file for \(name): \(codexRollout(job: job, processes: each)?.lastPathComponent ?? "none")")
        }
        // The same through the real look, with two stand-in writers as the app's check runs one:
        // each alone is its tab's session; two processes in one job each writing one offer nothing.
        let writers: [Process] = [own, other].map { file in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "exec 3>>\"$0\"; read x", file.path]
            p.standardInput = Pipe()
            try? p.run()
            return p
        }
        let pids = writers.map(\.processIdentifier)
        // The system names a file a process holds by its real path (/var is /private/var).
        let realHome = realpath(home.path, nil).map { p in defer { free(p) }; return URL(fileURLWithPath: String(cString: p)) } ?? home
        let opened = Date().addingTimeInterval(2)
        while pids.contains(where: { find(pids: [$0], claudeFolders: [], home: realHome)?.session == nil }) && Date() < opened { usleep(20_000) }
        let alone = find(pids: [pids[0]], claudeFolders: [], home: realHome), both = find(pids: pids, claudeFolders: [], home: realHome)
        writers.forEach { $0.terminate(); $0.waitUntilExit() }
        if alone?.session != codexWant || alone?.pid != pids[0] || both != nil {
            fails.append("the look at a job: one writer gives \(alone.map { "\($0)" } ?? "nil") (writer \(pids[0])), two writers of two sessions give \(both.map { "\($0)" } ?? "nil")")
        }

        for (tabs, want) in [(0, nil), (1, "The Claude Code or Codex session in one tab can be resumed when Termspace opens again."),
                             (3, "The Claude Code or Codex sessions in 3 tabs can be resumed when Termspace opens again.")] as [(Int, String?)]
        where quitNote(tabs: tabs) != want { fails.append("quit note for \(tabs) tabs: \(quitNote(tabs: tabs) ?? "nil")") }

        // The line run as typed in real shells, with shell words in every folder: it does the
        // one resume and nothing else. A stand-in for the program records what it was given.
        let odd = root.appendingPathComponent("it's $(touch pwned1) `touch pwned2`; touch pwned3 && !! \"q\" ~", isDirectory: true)
        let config = root.appendingPathComponent("conf $(touch pwned4)'; touch pwned5 #", isDirectory: true)
        let runs = root.appendingPathComponent("runs", isDirectory: true), out = root.appendingPathComponent("args.txt")
        let stand = root.appendingPathComponent("fake claude")
        for folder in [odd, config, runs] { try? fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try? Data("#!/bin/sh\nprintf '%s|%s|%s' \"$(pwd -P)\" \"$CLAUDE_CONFIG_DIR\" \"$*\" > '\(out.path)'\n".utf8).write(to: stand)
        chmod(stand.path, 0o755)
        let real = { (url: URL) in realpath(url.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? url.path }
        if let typed = Self.line(for: claude(odd.path, config.path), tabFolder: runs.path, claude: stand.path, codex: "codex", exists: { _ in true }) {
            for shell in [["/bin/sh", "-c"], ["/bin/bash", "--norc", "--noprofile", "-c"], ["/bin/zsh", "-f", "-o", "rcquotes", "-c"]] {
                try? fm.removeItem(at: out)
                let run = Process()
                run.executableURL = URL(fileURLWithPath: shell[0])
                run.arguments = Array(shell.dropFirst()) + [typed]
                run.currentDirectoryURL = runs
                run.environment = ["PATH": "/usr/bin:/bin", "HOME": runs.path]
                try? run.run()
                run.waitUntilExit()
                let got = (try? String(contentsOf: out, encoding: .utf8)) ?? "nothing"
                // A word that ran would have made its file where the shell was: before the cd, or after it.
                let pwned = ((try? fm.contentsOfDirectory(atPath: runs.path)) ?? []) + ((try? fm.contentsOfDirectory(atPath: odd.path)) ?? [])
                if got != "\(real(odd))|\(config.path)|--resume \(id)" || !pwned.isEmpty {
                    fails.append("\(shell[0]) ran the typed line as \(got), made \(pwned)")
                }
            }
        } else {
            fails.append("no line for folders with shell words in them")
        }
        return fails
    }
}
