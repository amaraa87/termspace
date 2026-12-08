import Foundation

/// What Claude Code last told its status line in one tab. The plugin's status line script
/// (Integrations/claude-code/statusline.sh) saves the JSON document Claude Code hands it as
/// `<status folder>/<tab id>.json`; this is the part of that document the app shows.
struct ClaudeStatus: Equatable {
    /// The model's short name, such as "Opus".
    var model: String?
    /// How full the context window is, 0 to 100.
    var contextUsedPercent: Double?
    /// The session's estimated cost so far.
    var costUSD: Double?
    /// The name the user or Claude Code gave the session.
    var sessionName: String?
    /// The folder Claude Code is working in.
    var directory: String?
    /// The size of the context window (200k, or 1M with extended context).
    var contextWindowSize: Int?
    var durationMs: Double?
    var linesAdded: Int?
    var linesRemoved: Int?
    /// The plan's usage windows (claude.ai plans only, after the first reply), as the status line
    /// gets them: the 5-hour and the weekly window.
    var limits: [Limit] = []

    struct Limit: Equatable, Sendable {
        var name: String
        /// 0 to 100.
        var usedPercent: Double
        var resetsAt: Date?
    }

    /// Nil when the data is not a JSON object: not ours, or cut short. A field that is missing,
    /// null, empty or of the wrong kind comes back nil, and keys this does not know are skipped,
    /// because Claude Code leaves fields out early in a session and adds new ones over time.
    static func parse(_ data: Data) -> ClaudeStatus? {
        guard let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func part(_ key: String) -> [String: Any] { doc[key] as? [String: Any] ?? [:] }
        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
        // JSON's true and false arrive as numbers too; they are not amounts.
        func number(_ value: Any?) -> Double? {
            (value as? NSNumber).flatMap { $0 === kCFBooleanTrue || $0 === kCFBooleanFalse ? nil : $0.doubleValue }
        }
        // Anything in the tab can write this file. A percentage is kept between 0 and 100 and a
        // cost at or above 0; a value that is no number at all (infinite) is not an amount.
        let used = number(part("context_window")["used_percentage"]).flatMap { $0.isFinite ? min(max($0, 0), 100) : nil }
        let cost = number(part("cost")["total_cost_usd"]).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        func amount(_ value: Any?) -> Double? { number(value).flatMap { $0.isFinite && $0 >= 0 && $0 < 1e15 ? $0 : nil } }
        let rates = part("rate_limits")
        let limits: [Limit] = [("five_hour", "5-hour window"), ("seven_day", "Weekly")].compactMap { key, name in
            guard let window = rates[key] as? [String: Any], let used = amount(window["used_percentage"]) else { return nil }
            return Limit(name: name, usedPercent: min(used, 100), resetsAt: amount(window["resets_at"]).map { Date(timeIntervalSince1970: $0) })
        }
        return ClaudeStatus(model: text(part("model")["display_name"]),
                            contextUsedPercent: used,
                            costUSD: cost,
                            sessionName: text(doc["session_name"]),
                            // Claude Code sends the folder twice; `cwd` is the older spelling.
                            directory: text(part("workspace")["current_dir"]) ?? text(doc["cwd"]),
                            contextWindowSize: amount(part("context_window")["context_window_size"]).map { Int($0) },
                            durationMs: amount(part("cost")["total_duration_ms"]),
                            linesAdded: amount(part("cost")["total_lines_added"]).map { Int($0) },
                            linesRemoved: amount(part("cost")["total_lines_removed"]).map { Int($0) },
                            limits: limits)
    }

    /// What a status frame from a remote machine says (see `frame(title:)`).
    enum TitleFrame: Equatable { case status(ClaudeStatus), clear, ignored }

    /// The plugin on a remote machine (an ssh session from a Termspace tab) has no status folder to
    /// write to, so it sends a short summary through the terminal stream as a window title (OSC 2):
    /// "termspace;1;m=Opus&c=42&w=98,1900000000", or "termspace;1;end" when its session ends. The
    /// title is the one sequence that arrives whole, every time, and that the app can swallow.
    /// nil = an ordinary title. A title that starts "termspace;" is never shown, even when it is not
    /// one this version reads (`.ignored`). Anchored at the start: zsh's integration titles the
    /// running command line, so a `printf '\e]2;termspace;…'` itself arrives as a title that only
    /// contains the prefix. Anything in the tab, or on the remote machine, can print one, so it is
    /// display data for this tab only: bounded, ranges checked, control characters taken out.
    static func frame(title: String) -> TitleFrame? {
        guard title.hasPrefix("termspace;") else { return nil }
        // Ghostty drops a title of 256 bytes or more whole; the plugin keeps its frames well under.
        guard title.utf8.count <= 255, title.hasPrefix("termspace;1;") else { return .ignored }
        let body = title.dropFirst("termspace;1;".count)
        if body == "end" { return .clear }
        var values: [String: String] = [:]
        for pair in body.split(separator: "&") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[..<eq])
            // Not URLComponents: its handling of characters it finds invalid changed in macOS 14.
            guard values[key] == nil, let value = String(pair[pair.index(after: eq)...]).removingPercentEncoding else { continue }
            values[key] = value
        }
        func number(_ text: String?, _ range: Range<Double>) -> Double? {
            text.flatMap(Double.init).flatMap { $0.isFinite && range.contains($0) ? $0 : nil }
        }
        func percent(_ text: String?) -> Double? { text.flatMap(Double.init).flatMap { $0.isFinite ? min(max($0, 0), 100) : nil } }
        // Control and format characters go (ESC, BEL, bidi overrides, zero-width marks): spelled out,
        // with no CharacterSet (see SSH.isValid for what one did in the Release build).
        func text(_ key: String, cap: Int) -> String? {
            guard let raw = values[key] else { return nil }
            let kept = String(String.UnicodeScalarView(raw.unicodeScalars.filter { ![.control, .format].contains($0.properties.generalCategory) }))
            let trimmed = String(kept.trimmingCharacters(in: .whitespacesAndNewlines).prefix(cap))
            return trimmed.isEmpty ? nil : trimmed
        }
        let limits: [Limit] = [("h", "5-hour window"), ("w", "Weekly")].compactMap { key, name in
            let parts = values[key]?.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).map(String.init) ?? []
            guard let used = percent(parts.first) else { return nil }
            return Limit(name: name, usedPercent: used, resetsAt: number(parts.dropFirst().first, 0..<1e11).map { Date(timeIntervalSince1970: $0) })
        }
        return .status(ClaudeStatus(model: text("m", cap: 40), contextUsedPercent: percent(values["c"]), costUSD: number(values["usd"], 0..<1e9),
                                    sessionName: text("n", cap: 40), directory: text("d", cap: 120),
                                    contextWindowSize: number(values["cw"], 1..<1e8).map { Int($0) }, durationMs: number(values["t"], 0..<1e13),
                                    limits: limits))
    }

    /// Pure checks of `parse` on sample documents, and of `frame(title:)` on sample titles, for the self-test. Empty = all good.
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        func parsed(_ json: String) -> ClaudeStatus? { parse(Data(json.utf8)) }

        // The shape Claude Code documents, shortened, with keys this app does not read.
        let full = parsed(#"""
            {"cwd": "/work/app", "session_id": "abc123", "session_name": "fix-login",
             "model": {"id": "claude-opus-5-5", "display_name": "Opus"},
             "workspace": {"current_dir": "/work/app/web", "project_dir": "/work/app", "added_dirs": []},
             "cost": {"total_cost_usd": 0.01234, "total_duration_ms": 45000},
             "context_window": {"context_window_size": 200000, "used_percentage": 8, "remaining_percentage": 92,
                                "current_usage": {"input_tokens": 8500}},
             "exceeds_200k_tokens": false, "rate_limits": {"five_hour": {"used_percentage": 23.5, "resets_at": 1794480000},
                                                           "seven_day": {"used_percentage": 140}, "spend_limit": {"used_usd": 3}},
             "someFutureKey": [1, {"a": null}]}
            """#)
        expect(full == ClaudeStatus(model: "Opus", contextUsedPercent: 8, costUSD: 0.01234, sessionName: "fix-login", directory: "/work/app/web",
                                    contextWindowSize: 200000, durationMs: 45000,
                                    limits: [Limit(name: "5-hour window", usedPercent: 23.5, resetsAt: Date(timeIntervalSince1970: 1794480000)),
                                             Limit(name: "Weekly", usedPercent: 100)]),
               "a full document is read, unknown keys beside the known ones: \(String(describing: full))")
        expect(parsed(#"{"context_window": {"used_percentage": 23.5}}"#)?.contextUsedPercent == 23.5, "a percentage with a fraction is read")
        expect(parsed(#"{"context_window": {"used_percentage": 1e20, "context_window_size": 1e300}, "cost": {"total_cost_usd": -3, "total_lines_added": 1e30, "total_duration_ms": -5}, "rate_limits": {"five_hour": {"used_percentage": -2}}}"#) == ClaudeStatus(contextUsedPercent: 100)
               && parsed(#"{"context_window": {"used_percentage": -1e20}}"#)?.contextUsedPercent == 0,
               "a percentage far outside 0 to 100 is brought back inside; a negative or absurdly large amount is none (a whole number from 1e300 would stop the app)")

        // Early in a session the percentage is null, and there is no session name yet.
        let early = parsed(#"{"cwd": "/work/app", "model": {"display_name": "Sonnet"}, "cost": {"total_cost_usd": 0}, "context_window": {"used_percentage": null, "current_usage": null}}"#)
        expect(early == ClaudeStatus(model: "Sonnet", contextUsedPercent: nil, costUSD: 0, sessionName: nil, directory: "/work/app"),
               "null and missing fields come back nil; the folder falls back to cwd: \(String(describing: early))")
        expect(parsed("{}") == ClaudeStatus(), "an empty document is a status with nothing known")
        expect(parsed(#"{"model": null, "cost": null, "context_window": null, "workspace": null, "session_name": null, "cwd": null}"#) == ClaudeStatus(),
               "a document of nulls is a status with nothing known")
        expect(parsed(#"{"model": "Opus", "cost": [1], "context_window": {"used_percentage": "8"}, "session_name": 7, "workspace": {"current_dir": ""}}"#) == ClaudeStatus(),
               "values of the wrong kind, and empty text, come back nil")
        let flags = parsed(#"{"cost": {"total_cost_usd": 1}, "context_window": {"used_percentage": true}}"#)
        expect(flags == ClaudeStatus(costUSD: 1), "true is not a number, a whole number is: \(String(describing: flags))")

        for (json, what) in [("", "no data"), ("not json", "text that is not JSON"), ("[1, 2]", "a list"), ("\"Opus\"", "a bare value"),
                             (#"{"model": {"display_name": "Op"#, "a document cut short")] {
            expect(parsed(json) == nil, "\(what) is not a status")
        }

        // Status frames from a remote machine, as window titles.
        func framed(_ title: String) -> ClaudeStatus? { if case .status(let s) = frame(title: title) { s } else { nil } }
        expect(frame(title: "vim notes.md") == nil && frame(title: "") == nil, "an ordinary title is not a frame")
        expect(frame(title: #"printf '\e]2;termspace;1;m=Opus\a'; sleep 2"#) == nil, "a command line that only contains a frame (zsh's title) is an ordinary title")
        let all = framed("termspace;1;m=Opus%204.5&c=42.5&cw=200000&usd=1.25&t=60000&h=30,1900000000&w=98,1900500000&n=fix-login&d=~%2Fapp")
        expect(all == ClaudeStatus(model: "Opus 4.5", contextUsedPercent: 42.5, costUSD: 1.25, sessionName: "fix-login", directory: "~/app",
                                   contextWindowSize: 200000, durationMs: 60000,
                                   limits: [Limit(name: "5-hour window", usedPercent: 30, resetsAt: Date(timeIntervalSince1970: 1900000000)),
                                            Limit(name: "Weekly", usedPercent: 98, resetsAt: Date(timeIntervalSince1970: 1900500000))]),
               "a full frame is read, percent-decoded: \(String(describing: all))")
        expect(frame(title: "termspace;1;end") == .clear, "end clears")
        expect(frame(title: "termspace;1;") == .status(ClaudeStatus()), "an empty frame: Claude Code is there, nothing reported yet")
        for title in ["termspace;2;m=X", "termspace;", "termspace;x", "termspace;1end"] {
            expect(frame(title: title) == .ignored, "\(title) is ours but not read: never a title, no status")
        }
        expect(framed("termspace;1;c=150&usd=-1&cw=abc&h=x,1") == ClaudeStatus(contextUsedPercent: 100), "out of range: a percentage is clamped, a negative cost and a word are none")
        expect(framed("termspace;1;c=-5&cw=0&t=-1&w=200") == ClaudeStatus(contextUsedPercent: 0, limits: [Limit(name: "Weekly", usedPercent: 100)]),
               "a negative percentage is 0, a window of 0 and a negative time are none, a window above 100 is 100")
        expect(framed("termspace;1;c=nan&usd=inf&t=1e999&cw=1e300") == ClaudeStatus(), "a value that is no number is none (a whole number from 1e300 would stop the app)")
        expect(framed("termspace;1;usd=1e9&cw=1e8&t=1e13&h=1,1e11") == ClaudeStatus(limits: [Limit(name: "5-hour window", usedPercent: 1)])
                && framed("termspace;1;usd=999999999&cw=99999999&t=9999999999999&h=1,99999999999")
                    == ClaudeStatus(costUSD: 999999999, contextWindowSize: 99999999, durationMs: 9999999999999,
                                    limits: [Limit(name: "5-hour window", usedPercent: 1, resetsAt: Date(timeIntervalSince1970: 99999999999))]),
               "a cost, window size, time or reset time at its bound is none, just under it is kept")
        expect(framed("termspace;1;m=%1B%5D2%3Bx%07Op%E2%80%AEus%E2%80%8B")?.model == "]2;xOpus", "ESC, BEL, a bidi override and a zero-width space are taken out of a name")
        expect(framed("termspace;1;m=%ZZ&n=ok") == ClaudeStatus(sessionName: "ok"), "a value that is not percent-encoded is skipped, the rest read")
        expect(framed("termspace;1;m=A&m=B&n=%20%20&d=")?.model == "A" && framed("termspace;1;n=%20%20&d=") == ClaudeStatus(),
               "the first value of a key wins; blank text is none")
        expect(framed("termspace;1;h=30") == ClaudeStatus(limits: [Limit(name: "5-hour window", usedPercent: 30)]), "a window without its reset time")
        expect(framed("termspace;1;h=30,1e12&w=5,-3") == ClaudeStatus(limits: [Limit(name: "5-hour window", usedPercent: 30), Limit(name: "Weekly", usedPercent: 5)]),
               "a reset time out of range is left out, the window kept")
        expect(framed("termspace;1;m=" + String(repeating: "a", count: 60) + "&d=" + String(repeating: "b", count: 150))
                == ClaudeStatus(model: String(repeating: "a", count: 40), directory: String(repeating: "b", count: 120)) && framed("termspace;1;m=" + String(repeating: "a", count: 60))?.model == String(repeating: "a", count: 40),
               "a name is cut to 40 characters, a folder to 120")
        expect(frame(title: "termspace;1;m=" + String(repeating: "a", count: 242)) == .ignored && framed("termspace;1;m=" + String(repeating: "a", count: 241)) != nil,
               "a frame over 255 bytes is not read (Ghostty drops those whole anyway)")
        expect(frame(title: "termspace;1;d=" + String(repeating: "%E4%B8%80", count: 120)) == .ignored && frame(title: "termspace;1;m=" + String(repeating: "一", count: 90)) == .ignored,
               "the bound is on bytes, not characters")
        return failed
    }
}

/// Setting up the Claude Code plugin that ships inside the app (Integrations/claude-code). The
/// app only copies the plugin into its own support folder and tells the user what to run. It
/// never changes anything under ~/.claude: Claude Code's own commands do that, run by the user.
enum ClaudeCodeIntegration {
    /// The plugin's name and its marketplace's name, as its two manifests under .claude-plugin
    /// spell them. Claude Code installs a plugin as "name@marketplace".
    // ponytail: the name is written here and in both manifests. test.sh pins the manifests to
    // it and selfCheck pins these, so a rename in one place fails a test; read the manifests
    // instead if the name ever has to change often.
    static let pluginID = "termspace@termspace"
    static let marketplace = "termspace"

    /// Copies the plugin folder out of the app bundle to `<support>/claude-code`, replacing an
    /// older copy, and returns where it is. That folder is the plugin's marketplace. Claude Code
    /// installs from it into its own cache, one folder per plugin.json version, and runs the hooks
    /// from there; the status line entry runs `statusline.sh` from this folder. So a replaced copy
    /// updates the status line at once, and the hooks once plugin.json's version is raised and the
    /// user runs `claude plugin update` (`updateCommand`). Raise the version with every change here.
    static func install(from bundled: URL, to support: URL) throws -> URL {
        let fm = FileManager.default
        let target = support.appendingPathComponent("claude-code", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        // Copied to a folder that belongs to this call alone and then swapped in: a copy that
        // fails leaves the old plugin whole, a Claude Code session that is running never finds
        // the folder half-filled, and two copies of the app installing at the same moment
        // cannot swap in each other's unfinished copy.
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: support, create: true)
        defer { try? fm.removeItem(at: staging) }
        let fresh = staging.appendingPathComponent("claude-code", isDirectory: true)
        try fm.copyItem(at: bundled, to: fresh)
        _ = try fm.replaceItemAt(target, withItemAt: fresh)
        return target
    }

    /// Whether a copy the user installed earlier differs from the plugin in this app, file for
    /// file. A normal launch (not a test run) then replaces it (see `install` for what that does and
    /// does not update). No copy installed = nothing to update.
    static func needsUpdate(bundled: URL, installed: URL) -> Bool {
        FileManager.default.fileExists(atPath: installed.path) && !FileManager.default.contentsEqual(atPath: bundled.path, andPath: installed.path)
    }

    /// Brings Claude Code's installed copy of the plugin up to a newer plugin.json version.
    static let updateCommand = "claude plugin update \(pluginID)"

    /// The "version" of the plugin folder at `folder` (its .claude-plugin/plugin.json), nil when unreadable.
    static func version(ofPluginAt folder: URL) -> String? {
        let manifest = folder.appendingPathComponent(".claude-plugin/plugin.json")
        guard let data = try? Data(contentsOf: manifest), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["version"] as? String
    }

    /// After a launch replaced the user's copy: the toast that tells them to run `updateCommand`,
    /// when the version changed (Claude Code keeps running the hooks of the old one until then).
    /// nil when the version is the same (only the status line changed, and that is already live),
    /// or when Claude Code has not installed the plugin (a status-line-only setup: nothing to update).
    static func updateNotice(from old: String?, to new: String?, registered: Bool) -> (title: String, body: String)? {
        guard registered, let new, old != new else { return nil }
        return ("Claude plugin is now \(new)", "Run \(updateCommand), then restart Claude Code.")
    }

    /// Whether Claude Code lists this plugin as installed in one of its config folders
    /// (plugins/installed_plugins.json, as Claude Tools reads it).
    static func isRegistered(in folders: [URL]) -> Bool {
        folders.contains { folder in
            guard let data = boundedFile(at: folder.appendingPathComponent("plugins/installed_plugins.json").path, limit: 4 << 20),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let installed = root["plugins"] as? [String: Any] else { return false }
            return !((installed[pluginID] as? [Any]) ?? []).isEmpty
        }
    }

    /// The two commands that register the folder with Claude Code and switch the plugin on, one
    /// per line, for the user to run in a terminal.
    static func installCommands(pluginAt plugin: URL) -> String {
        "claude plugin marketplace add \(AIResume.shellQuoted(plugin.path))\nclaude plugin install \(pluginID)"
    }

    /// The entry for ~/.claude/settings.json that makes Claude Code run the plugin's status line
    /// script. A plugin cannot set the status line itself, so this one step is by hand.
    static func statusLineEntry(pluginAt plugin: URL) -> String {
        // `sh <script>`: works even if the copy lost the script's executable bit.
        let command = "sh " + AIResume.shellQuoted(plugin.appendingPathComponent("statusline.sh").path)
        return "\"statusLine\": { \"type\": \"command\", \"command\": \(jsonText(command)) }"
    }

    /// Everything the user has to do, in order, as plain text for the install sheet.
    static func instructions(pluginAt plugin: URL) -> String {
        """
        Needs Claude Code 2.1.141 or later (claude --version).

        1. Let tabs show when Claude Code is working and when it needs you.
           Run these two commands in a terminal, once:

        \(installCommands(pluginAt: plugin))

        2. Let Termspace show Claude Code's model, context use and cost.
           Add this entry to ~/.claude/settings.json, inside its outer { }. Entries there are
           separated by commas: put one after this entry if another follows it, or after the
           entry before it if this one comes last.

        \(statusLineEntry(pluginAt: plugin))

           Already have a "statusLine" there? Keep it. Change only its "command" to the one
           above, and put the command you had, exactly as it was, into "env":

        "env": { "TERMSPACE_STATUSLINE_CMD": "<the command you had>" }

        3. Start Claude Code in a Termspace tab. In a session that is already running, type
           /reload-plugins instead.

        After a Termspace update that changes the plugin, run this once, then restart Claude Code:

        \(updateCommand)

        To remove it later: run the command below, delete the "statusLine" entry (or put your
        own command back), and delete TERMSPACE_STATUSLINE_CMD from "env".

        claude plugin marketplace remove \(marketplace)
        """
    }

    /// Checks `install` (a first copy, then a replacement) in a scratch folder, and the quoting
    /// in the instructions, for the self-test. Empty = all good.
    static func selfCheck(in tmp: URL) -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        let fm = FileManager.default
        let bundled = tmp.appendingPathComponent("claude-check/bundled/claude-code")
        let support = tmp.appendingPathComponent("claude-check/Application Support")
        func write(_ text: String, _ name: String) {
            let file = bundled.appendingPathComponent(name)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: file)
        }
        try? fm.removeItem(at: tmp.appendingPathComponent("claude-check"))
        write("{}", ".claude-plugin/plugin.json")
        write("one", "statusline.sh")
        write("old", "hooks/left-over.sh")
        func read(_ name: String, in folder: URL) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

        expect(version(ofPluginAt: bundled) == nil, "a plugin.json without a version has none")
        let first = try? install(from: bundled, to: support)
        expect(first?.path == support.appendingPathComponent("claude-code").path, "the plugin goes to <support>/claude-code")
        expect(first.flatMap { read("statusline.sh", in: $0) } == "one" && first.flatMap { read(".claude-plugin/plugin.json", in: $0) } == "{}",
               "a first install copies the folder, hidden parts too")
        try? fm.removeItem(at: bundled.appendingPathComponent("hooks"))
        write("two", "statusline.sh")
        let second = try? install(from: bundled, to: support)
        expect(second == first && second.flatMap { read("statusline.sh", in: $0) } == "two"
                && !fm.fileExists(atPath: support.appendingPathComponent("claude-code/hooks").path),
               "a second install replaces the older copy, files that are gone included")
        expect((try? fm.contentsOfDirectory(atPath: support.path)) == ["claude-code"], "nothing else is left in the support folder")
        expect(read("statusline.sh", in: bundled) == "two", "the bundled folder is left as it was")
        expect((try? install(from: tmp.appendingPathComponent("claude-check/missing"), to: support)) == nil
                && second.flatMap { read("statusline.sh", in: $0) } == "two", "an install that fails leaves the installed copy alone")

        // A path with a space, an apostrophe and a quotation mark must survive both the shell and JSON.
        let odd = URL(fileURLWithPath: "/Users/o'neil/Application Support/a \"b\"/claude-code")
        expect(installCommands(pluginAt: odd) == "claude plugin marketplace add '/Users/o'\\''neil/Application Support/a \"b\"/claude-code'\nclaude plugin install termspace@termspace",
               "the install commands quote the folder for a shell: \(installCommands(pluginAt: odd))")
        let entry = (try? JSONSerialization.jsonObject(with: Data("{\(statusLineEntry(pluginAt: odd))}".utf8))) as? [String: [String: String]]
        expect(entry == ["statusLine": ["type": "command", "command": "sh '/Users/o'\\''neil/Application Support/a \"b\"/claude-code/statusline.sh'"]],
               "the settings entry is valid JSON holding the quoted command: \(statusLineEntry(pluginAt: odd))")
        let text = instructions(pluginAt: odd)
        expect(text.contains(installCommands(pluginAt: odd)) && text.contains(statusLineEntry(pluginAt: odd))
                && text.contains("claude plugin marketplace remove termspace") && text.contains("TERMSPACE_STATUSLINE_CMD")
                && text.contains("claude plugin update termspace@termspace"),
               "the instructions hold the commands, the settings entry, how to update and how to remove it")
        write(#"{"name": "termspace", "version": "1.1.0"}"#, ".claude-plugin/plugin.json")
        expect(version(ofPluginAt: bundled) == "1.1.0", "the version is read from plugin.json")
        expect(updateNotice(from: "1.0.0", to: "1.1.0", registered: true)?.body.contains("claude plugin update termspace@termspace") == true
                && updateNotice(from: nil, to: "1.1.0", registered: true) != nil && updateNotice(from: "1.1.0", to: "1.1.0", registered: true) == nil
                && updateNotice(from: "1.0.0", to: nil, registered: true) == nil && updateNotice(from: "1.0.0", to: "1.1.0", registered: false) == nil,
               "a raised plugin version brings the update notice, the same version or a plugin Claude Code never installed none")
        let config = tmp.appendingPathComponent("claude-check/config"), list = config.appendingPathComponent("plugins/installed_plugins.json")
        try? fm.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(#"{"version": 2, "plugins": {"other@else": [{"scope": "user"}]}}"#.utf8).write(to: list)
        let without = isRegistered(in: [config])
        try? Data(#"{"version": 2, "plugins": {"termspace@termspace": [{"scope": "user", "version": "1.0.0"}]}}"#.utf8).write(to: list)
        expect(!without && isRegistered(in: [config]) && !isRegistered(in: [tmp.appendingPathComponent("claude-check/nowhere")]),
               "the plugin counts as installed only where Claude Code's installed_plugins.json lists it")
        try? fm.removeItem(at: tmp.appendingPathComponent("claude-check"))
        return failed
    }

    /// A JSON string, quotation marks included.
    private static func jsonText(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}
