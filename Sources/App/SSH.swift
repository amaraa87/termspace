import Foundation

/// Remote tabs. A remote tab is a local shell in which the app types an ssh command: what runs is
/// on screen, ssh reads the user's own `~/.ssh/config`, agent and keys, and when the connection
/// ends the shell is still there. The app keeps the host name and nothing else.
@MainActor
enum SSH {
    /// The system client. Only the self-test points this at a stand-in.
    static var path = "/usr/bin/ssh"

    /// True for one plain host word: `host`, `user@host`, an alias from `~/.ssh/config`, a bare
    /// IPv6 address (no brackets: ssh takes those literally). Deliberately narrow, because the
    /// word is typed into a shell: no spaces, quotes or shell characters, and no leading "-" that
    /// ssh would read as an option. Ports, jump hosts and keys belong in `~/.ssh/config`.
    nonisolated static func isValid(_ destination: String) -> Bool {
        guard !destination.isEmpty, !destination.hasPrefix("-"), destination.utf8.count <= 255 else { return false }
        // Spelled out, with no CharacterSet: handed over as `allowed.contains`, that set's test
        // answered "no" for every character in the optimised (Release) build of the app, and
        // every host was refused there. The Release self-test is what showed it.
        return destination.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || "._@:%+-".unicodeScalars.contains(scalar)
        }
    }

    /// The line typed into the shell. `env` so it reads the same in zsh, bash and fish.
    /// TERM: most servers have no terminfo entry for xterm-ghostty, and without one backspace,
    /// clear, vim and tmux misbehave there.
    /// LC_TERMSPACE=1: the Termspace plugin on the server switches on only when it sees it (it then
    /// forwards Claude Code's figures, see `ClaudeStatus.frame(title:)`). ssh sends `LC_*` by
    /// default on macOS, so the user's own config is not overridden (`-o SetEnv` would replace its
    /// SetEnv lines); `SetEnv LC_TERMSPACE=0` for a host there stops it (ssh sends SetEnv after
    /// SendEnv, so the server keeps the 0; `SendEnv -LC_TERMSPACE` does not, it never removes
    /// `LC_*`). A constant, never the tab id.
    // ponytail: every host gets xterm-256color. Add a per-host switch once someone installs
    // Ghostty's terminfo on a server and wants its extras.
    static func command(for destination: String) -> String {
        "/usr/bin/env TERM=xterm-256color LC_TERMSPACE=1 \(path) -- '\(destination)'"
    }

    /// Host aliases in an ssh config text, in order, without patterns (`*`, `?`, `!`).
    // ponytail: the top-level file only; files pulled in with `Include` are not read.
    nonisolated static func hosts(inConfig text: String) -> [String] {
        var hosts: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard words.first?.lowercased() == "host" else { continue }
            for word in words.dropFirst() where isValid(word) && !hosts.contains(word) { hosts.append(word) }
        }
        return hosts
    }

    static var configuredHosts: [String] {
        hosts(inConfig: boundedText(at: NSHomeDirectory() + "/.ssh/config", limit: largestOwnFile) ?? "")
    }
}

// MARK: - Checks

extension SSH {
    /// The ssh function a tab's zsh and bash get (`Integrations/shell/termspace-ssh.sh`, README "A
    /// plain ssh typed in a tab"), run from `script` in both shells without a terminal, with a
    /// stand-in named ssh that records each call with its number of arguments, so one split or
    /// joined shows: TERM changes only while it is exactly xterm-ghostty, the user's TERM (another
    /// xterm one), `command ssh`, a script, the user's own function and an alias are kept, the
    /// arguments arrive as typed, and ssh's exit status comes back. PATH is the stand-in's folder and /bin only, so a missing
    /// stand-in is "command not found", never the real ssh. Everything it writes stays under `dir`.
    /// Returns the failures.
    nonisolated static func functionCheck(script: URL, in dir: URL) -> [String] {
        var fails: [String] = []
        let fm = FileManager.default, root = dir.appendingPathComponent("ssh-function"), bin = root.appendingPathComponent("bin")
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let stub = bin.appendingPathComponent("ssh"), out = root.appendingPathComponent("calls.txt")
        try? Data("#!/bin/sh\necho \"$# $* TERM=$TERM\" >> \"$OUT\"\ncase \"$*\" in *fail.invalid*) exit 7 ;; esac\n".utf8).write(to: stub)
        chmod(stub.path, 0o755)
        // The two paths come in as variables (F, OUT), so the texts need no quoting.
        let runs: [(name: String, text: String, want: [String])] = [
            ("rules", #"source "$F"; ssh -t a.invalid 'tmux new -A -s main'; TERM=xterm-kitty ssh b.invalid 'uname -a'; command ssh c.invalid; sh -c 'ssh d.invalid'; ssh fail.invalid; echo "status $? shell $TERM" >> "$OUT""#,
             ["3 -t a.invalid tmux new -A -s main TERM=xterm-256color", "2 b.invalid uname -a TERM=xterm-kitty", "1 c.invalid TERM=xterm-ghostty",
              "1 d.invalid TERM=xterm-ghostty", "1 fail.invalid TERM=xterm-256color", "status 7 shell xterm-ghostty"]),
            ("own function", #"function ssh { command ssh -o User=mine "$@"; }; source "$F"; ssh e.invalid"#, ["3 -o User=mine e.invalid TERM=xterm-ghostty"]),
            ("alias", #"alias ssh='ssh -A'; source "$F"; eval 'ssh f.invalid'"#, ["2 -A f.invalid TERM=xterm-256color"]),
        ]
        for shell in [["/bin/zsh", "-f", "-c"], ["/bin/bash", "--noprofile", "--norc", "-c"]] {
            for run in runs {
                try? fm.removeItem(at: out)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: shell[0])
                // A bash without a terminal expands no alias unless told to.
                p.arguments = Array(shell.dropFirst()) + [(shell[0] == "/bin/bash" && run.name == "alias" ? "shopt -s expand_aliases; " : "") + run.text]
                p.environment = ["PATH": bin.path + ":/bin", "TERM": "xterm-ghostty", "F": script.path, "OUT": out.path, "HOME": root.path]
                p.standardInput = FileHandle.nullDevice
                let err = Pipe()
                p.standardOutput = FileHandle.nullDevice
                p.standardError = err
                do { try p.run() } catch { fails.append("\(shell[0]) did not start: \(error)"); continue }
                let said = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                let got = ((try? String(contentsOf: out, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
                if got != run.want { fails.append("\(shell[0]) \(run.name): \(got), want \(run.want) \(said.prefix(200))") }
            }
        }
        return fails
    }
}
