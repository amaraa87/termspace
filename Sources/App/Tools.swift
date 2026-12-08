import Foundation

/// A tool Claude Code is asked for by name at its prompt. It is a skill or a command, from a plugin,
/// from the user's own Claude Code folder, or from Claude Code itself (Settings › Claude Tools). A pinned one
/// is a sidebar button that types its command into the focused Claude Code tab, never run.
struct ClaudeTool: Equatable, Sendable, Identifiable {
    var id: String { command }
    /// What a pin types: "/amar-kit:ship", "/simplify".
    var command: String
    var summary: String
    /// Where it comes from, for its heading in the list: a plugin's name, "Your skills and commands",
    /// "Claude Code".
    var source: String
    /// Its plugin is switched off in Claude Code's own settings: typed, Claude Code won't know it.
    var off = false
}

enum ClaudeTools {
    static let builtInSource = "Claude Code", ownSource = "Your skills and commands"

    /// Claude Code's own commands worth a click. Some open a picker with no argument (/model,
    /// /advisor, /effort); /ship commits, pushes and opens a pull request once you press Return.
    // shortcut: from https://code.claude.com/docs/en/commands.md for Claude Code 2.1.335. Claude Code lists its commands nowhere on disk, so a newer one's are added here by hand, or by the user with Add Command.
    static let builtIn: [ClaudeTool] = [
        ("/ship", "Commit, push and open a pull request"),
        ("/code-review", "Review the current diff"),
        ("/simplify", "Clean up the changed code and apply the fixes"),
        ("/security-review", "Security review of the branch's changes"),
        ("/diff", "Review the working tree's changes"),
        ("/model", "Choose the model"),
        ("/advisor", "Turn the advisor on, choose its model, or turn it off"),
        ("/effort", "Choose the reasoning effort"),
        ("/context", "Show how the context is used"),
        ("/usage", "The session's cost and the plan's limits"),
        ("/compact", "Summarize the conversation to free context"),
        ("/clear", "Start a new conversation"),
        ("/init", "Write a CLAUDE.md for the project"),
        ("/doctor", "Check the setup and propose fixes"),
        ("/status", "Version, model, account and connections"),
        ("/tasks", "Background tasks"),
        ("/recap", "A recap of the session"),
        ("/loop", "Repeat a prompt while the session is open"),
        ("/schedule", "Set up a scheduled task in the cloud"),
    ].map { ClaudeTool(command: $0.0, summary: $0.1, source: builtInSource) }

    /// The ones pinned until the user picks their own: Claude Code's that are easy to miss.
    static let defaultPins = ["/ship", "/code-review", "/simplify", "/advisor", "/model"]

    /// A command a pin may type: a slash and a plain name, `plugin:name` or `name`, checked to the
    /// very end. A space, a quote or a line break would type more than a command, or run it.
    static func allowsCommand(_ text: String) -> Bool {
        text.range(of: #"\A/[A-Za-z0-9][A-Za-z0-9._-]*(:[A-Za-z0-9][A-Za-z0-9._-]*)?\z"#, options: .regularExpression) != nil
    }

    /// Every tool for a Claude Code config folder (`~/.claude`, or a second account's `~/.claude-<name>`). Claude
    /// Code's own come first, then the user's own skills and commands, then each plugin's in name
    /// order: installed plugins, and the plugins in its `skills` folder. Names that can't be typed
    /// as a command are left out.
    static func all(configFolder: URL) -> [ClaudeTool] {
        var tools = builtIn
        let fm = FileManager.default
        let skills = configFolder.appendingPathComponent("skills")
        // Your own: a skill folder with a SKILL.md and no plugin manifest, and a command file.
        for name in entries(of: skills) where !fm.fileExists(atPath: skills.appendingPathComponent("\(name)/.claude-plugin/plugin.json").path) {
            let file = skills.appendingPathComponent("\(name)/SKILL.md")
            guard fm.fileExists(atPath: file.path) else { continue }
            let f = frontmatter(file)
            guard !hidden(f) else { continue }
            tools.append(ClaudeTool(command: "/" + (f["name"] ?? name), summary: f["description"] ?? "", source: ownSource))
        }
        let commands = configFolder.appendingPathComponent("commands")
        for name in entries(of: commands) where name.hasSuffix(".md") {
            let f = frontmatter(commands.appendingPathComponent(name))
            guard !hidden(f) else { continue }
            tools.append(ClaudeTool(command: "/" + String(name.dropLast(3)), summary: f["description"] ?? "", source: ownSource))
        }
        // Plugins: installed_plugins.json's, each at its user entry when it has one, then the
        // skills folder's (`claude plugin init`), which load unless switched off. A user install is
        // on where the user's settings say so; a project's is switched on in the project's own, so
        // it is off only where the user's say false.
        let enabled = enabledPlugins(in: configFolder)
        var plugins: [(folder: URL, key: String, on: Bool)] = []
        if let data = boundedFile(at: configFolder.appendingPathComponent("plugins/installed_plugins.json").path, limit: largestOwnFile),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let installed = root["plugins"] as? [String: Any] {
            for key in installed.keys.sorted() {
                let list = (installed[key] as? [[String: Any]]) ?? []
                guard let entry = list.first(where: { $0["scope"] as? String == "user" }) ?? list.first,
                      let path = entry["installPath"] as? String else { continue }
                plugins.append((URL(fileURLWithPath: path), key, entry["scope"] as? String == "user" ? enabled[key] ?? false : enabled[key] != false))
            }
        }
        for name in entries(of: skills) where fm.fileExists(atPath: skills.appendingPathComponent("\(name)/.claude-plugin/plugin.json").path) {
            let folder = skills.appendingPathComponent(name), plugin = manifest(folder)?["name"] as? String ?? name
            plugins.append((folder, "\(plugin)@skills-dir", enabled["\(plugin)@skills-dir"] ?? true))
        }
        for plugin in plugins { tools += pluginTools(plugin.folder, key: plugin.key, on: plugin.on) }
        var seen = Set<String>()
        return tools.filter { allowsCommand($0.command) && seen.insert($0.command).inserted }
    }

    /// A plugin's skills and commands as `/plugin:name`, from its standard folders and any the
    /// manifest adds inside it. A manifest that is there but can't be read gives none.
    static func pluginTools(_ folder: URL, key: String, on: Bool) -> [ClaudeTool] {
        let fm = FileManager.default
        var manifest: [String: Any] = [:]
        if fm.fileExists(atPath: folder.appendingPathComponent(".claude-plugin/plugin.json").path) {
            guard let read = Self.manifest(folder) else { return [] }
            manifest = read
        }
        let plugin = (manifest["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(key.split(separator: "@").first ?? "")
        func folders(_ key: String) -> [URL] {
            let added = (manifest[key] as? String).map { [$0] } ?? (manifest[key] as? [String]) ?? []
            var seen = Set<String>()
            return ([key] + added).map { folder.appendingPathComponent($0).standardizedFileURL }
                .filter { $0.path.hasPrefix(folder.standardizedFileURL.path + "/") && seen.insert($0.path).inserted }
        }
        var tools: [ClaudeTool] = []
        for dir in folders("skills") {
            for name in entries(of: dir) {
                let file = dir.appendingPathComponent("\(name)/SKILL.md")
                guard fm.fileExists(atPath: file.path) else { continue }
                let f = frontmatter(file)
                guard !hidden(f) else { continue }
                tools.append(ClaudeTool(command: "/\(plugin):\(f["name"] ?? name)", summary: f["description"] ?? "", source: plugin, off: !on))
            }
        }
        for dir in folders("commands") {
            for name in entries(of: dir) where name.hasSuffix(".md") {
                let f = frontmatter(dir.appendingPathComponent(name))
                guard !hidden(f) else { continue }
                tools.append(ClaudeTool(command: "/\(plugin):\(name.dropLast(3))", summary: f["description"] ?? "", source: plugin, off: !on))
            }
        }
        return tools
    }

    /// `enabledPlugins` from the user's settings: names and booleans only, nothing else of the file.
    static func enabledPlugins(in configFolder: URL) -> [String: Bool] {
        guard let data = boundedFile(at: configFolder.appendingPathComponent("settings.json").path, limit: largestOwnFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let map = root["enabledPlugins"] as? [String: Any] else { return [:] }
        return map.compactMapValues { $0 as? Bool }
    }

    static func manifest(_ folder: URL) -> [String: Any]? {
        boundedFile(at: folder.appendingPathComponent(".claude-plugin/plugin.json").path, limit: largestOwnFile)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static func entries(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// A skill or command only Claude calls: `user-invocable: false` (any case, a comment after it).
    static func hidden(_ frontmatter: [String: String]) -> Bool {
        frontmatter["user-invocable"].map { $0.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces).lowercased() == "false" } ?? false
    }

    /// `name`, `description` and `user-invocable` from a Markdown file's front matter, one line each.
    // shortcut: single-line values only; a folded (`>`) description shows as ">".
    static func frontmatter(_ file: URL) -> [String: String] {
        guard let data = boundedFile(at: file.path, limit: largestOwnFile), let text = String(data: data, encoding: .utf8) else { return [:] }
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var out: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" ") else { continue }
            let key = String(line[..<colon]), value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard ["name", "description", "user-invocable"].contains(key), !value.isEmpty else { continue }
            out[key] = value.count > 1 && (value.hasPrefix("\"") && value.hasSuffix("\"") || value.hasPrefix("'") && value.hasSuffix("'"))
                ? String(value.dropFirst().dropLast()) : value
        }
        return out
    }

    /// The reader on a made-up config folder: Claude Code's own first, your skill and command, an
    /// installed plugin's skills and command (switched on), a project's plugin (not off), one switched
    /// off and one the user's settings don't name (off), a skills-folder plugin, a name that can't be
    /// typed and skills and commands only Claude may call left out, a broken manifest giving none;
    /// and which commands a pin may type.
    static func selfCheck(in dir: URL) -> [String] {
        var fails: [String] = []
        let root = dir.appendingPathComponent("tools-fixture"), fm = FileManager.default
        try? fm.removeItem(at: root)
        func write(_ text: String, _ path: String) {
            let url = root.appendingPathComponent(path)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        write(#"{"plugins": {"guard@market": [{"scope": "project", "installPath": "\#(root.path)/elsewhere"}, {"scope": "user", "installPath": "\#(root.path)/cache/guard"}], "quiet@market": [{"scope": "user", "installPath": "\#(root.path)/cache/quiet"}], "broken@market": [{"scope": "user", "installPath": "\#(root.path)/cache/broken"}], "proj@market": [{"scope": "project", "installPath": "\#(root.path)/cache/proj"}], "loose@market": [{"scope": "user", "installPath": "\#(root.path)/cache/loose"}]}}"#,
              "config/plugins/installed_plugins.json")
        write(#"{"enabledPlugins": {"guard@market": true, "quiet@market": false, "mine@skills-dir": false}}"#, "config/settings.json")
        write("---\nname: ship\ndescription: \"Ships it.\"\n---\nbody\n", "cache/guard/skills/shipper/SKILL.md")
        write("no front matter\n", "cache/guard/skills/plain/SKILL.md")
        write("---\nname: bad name\n---\n", "cache/guard/skills/spaced/SKILL.md")
        write("x", "cache/guard/commands/check.md")
        write("---\nname: inner\nuser-invocable: false\n---\n", "cache/guard/skills/inner/SKILL.md")
        write("x", "cache/proj/commands/run.md")
        write("x", "cache/loose/commands/go.md")
        write("---\nuser-invocable: FALSE\n---\n", "cache/guard/commands/inner.md")
        write("---\nuser-invocable: False # internal\n---\n", "config/commands/secret.md")
        write("---\nname: hidden\nuser-invocable: false\n---\n", "config/skills/hidden/SKILL.md")
        write("x", "cache/guard/workflows/assess.js")
        write(#"{"name": "quiet"}"#, "cache/quiet/.claude-plugin/plugin.json")
        write("---\ndescription: Hush.\n---\n", "cache/quiet/commands/hush.md")
        write("{not json", "cache/broken/.claude-plugin/plugin.json")
        write("x", "cache/broken/commands/never.md")
        write(#"{"name": "mine"}"#, "config/skills/mine/.claude-plugin/plugin.json")
        write("x", "config/skills/mine/commands/go.md")
        write("---\nname: draw\ndescription: Draws.\n---\n", "config/skills/drawing/SKILL.md")
        write("not a skill", "config/skills/notes/readme.txt")
        write("---\ndescription: Mine.\n---\n", "config/commands/deploy.md")
        let tools = all(configFolder: root.appendingPathComponent("config"))
        let got = tools.filter { $0.source != builtInSource }.map { "\($0.command) \($0.source)\($0.off ? " off" : "") \($0.summary)" }
        let want = ["/draw Your skills and commands Draws.", "/deploy Your skills and commands Mine.",
                    "/guard:plain guard ", "/guard:ship guard Ships it.", "/guard:check guard ", "/loose:go loose off ", "/proj:run proj ",
                    "/quiet:hush quiet off Hush.", "/mine:go mine off "]
        if got != want { fails.append("the tools read \(got)") }
        if tools.prefix(builtIn.count).map(\.command) != builtIn.map(\.command) { fails.append("Claude Code's own are not first") }
        if !Set(defaultPins).isSubset(of: Set(builtIn.map(\.command))) { fails.append("a default pin is not one of Claude Code's own") }
        let allowed = ["/ship", "/amar-kit:ship", "/a.b_c-d:e.f"], refused = ["ship", "/", "/a b", "/a\n", "/a:b:c", "/-x", "/a;rm", "/a'", "/:a", "/a:"]
        if let wrong = allowed.first(where: { !allowsCommand($0) }) ?? refused.first(where: allowsCommand) { fails.append("allowsCommand is wrong for \(wrong.debugDescription)") }
        try? fm.removeItem(at: root)
        return fails
    }
}
