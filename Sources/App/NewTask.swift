import Foundation

/// Workspace › New Task… and Remove Task… (design `_plan/designs/new-task-worktree.md`): a git
/// worktree on a new branch per task, beside the repository in `<repo>-wt/<task>`, and its cleanup.
/// These are the only commands Termspace runs that change a repository. Each goes through
/// `GitChanges.run` (argv, no shell, hooks and every network protocol off, no prompts), the sheet
/// shows exactly the argv that runs, and nothing here ever forces: no `--force`, `-B` or `-D`, so
/// git's own refusals guard uncommitted work and unmerged branches.
enum NewTask {
    /// One git run: where, and the words after `git` and `GitChanges.safety`. The sheet shows this
    /// value and the run uses it, so what is shown is what runs.
    struct Command: Equatable, Sendable {
        var cwd: String
        var arguments: [String]
    }

    /// A word a shell reads as itself: left bare when it is plainly safe, else quoted.
    nonisolated static func word(_ text: String) -> String {
        // Not a leading "=": zsh reads "=name" as the path of the command name.
        let plain = !text.isEmpty && !text.hasPrefix("=") && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_./=@:+,%".unicodeScalars.contains($0)) }
        return plain ? text : AIResume.shellQuoted(text)
    }

    /// What the sheet shows: `git` and the command's own words.
    nonisolated static func display(_ c: Command) -> String { (["git"] + c.arguments).map(word).joined(separator: " ") }

    /// The whole run, ready to paste into a terminal: the folder, every variable Termspace removes
    /// or sets, git, every safety flag, then the command's words.
    nonisolated static func exactLine(_ c: Command, git: String) -> String {
        let env = ["env"] + GitChanges.removedVariables.flatMap { ["-u", $0] } + GitChanges.setVariables.map { "\($0.0)=\($0.1)" }
        return "cd \(word(c.cwd)) && " + (env + [git] + GitChanges.safety + c.arguments).map(word).joined(separator: " ")
    }

    // MARK: Names and folders

    nonisolated static func taskNameProblem(_ name: String) -> String? {
        let allowed = name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
        // The name is also the branch's first guess, so git's ends-with rules apply to it too.
        let ok = !name.isEmpty && name.count <= 64 && allowed && !name.hasPrefix(".") && !name.hasPrefix("-")
            && !name.hasSuffix(".") && !name.hasSuffix(".lock") && !name.contains("..")
        return ok ? nil : "A task name is one word of letters, digits, “.”, “_” and “-”, at most 64, not starting with “.” or “-”."
    }

    /// git check-ref-format's rules for `refs/heads/<name>`, and `git branch`'s own (no leading
    /// "-", not HEAD). One sentence per rule broken; then a name that exists, compared without
    /// case (this Mac's disk does not tell "Main" from "main").
    nonisolated static func branchProblem(_ name: String, existing: [String]) -> String? {
        var problems: [String] = []
        func rule(_ broken: Bool, _ sentence: String) { if broken { problems.append(sentence) } }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        rule(name.isEmpty, "A branch needs a name.")
        rule(name.hasPrefix("-"), "A branch name cannot start with “-”.")
        rule(name == "HEAD" || name == "@", "A branch cannot be named \(name).")
        rule(parts.contains { $0.hasPrefix(".") }, "No part of a branch name can start with “.”.")
        rule(parts.contains { $0.hasSuffix(".lock") }, "No part of a branch name can end with “.lock”.")
        rule(name.contains(".."), "A branch name cannot contain “..”.")
        rule(name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }, "A branch name cannot contain a control character.")
        rule(name.contains { " ~^:?*[\\".contains($0) }, "A branch name cannot contain a space or any of ~ ^ : ? * [ \\.")
        rule(!name.isEmpty && (name.hasPrefix("/") || name.hasSuffix("/") || name.contains("//")), "A branch name cannot start or end with “/”, or have “//”.")
        rule(name.hasSuffix("."), "A branch name cannot end with “.”.")
        rule(name.contains("@{"), "A branch name cannot contain “@{”.")
        if !problems.isEmpty { return problems.joined(separator: " ") }
        if let same = existing.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return same == name ? "A branch named \(name) already exists. Pick another name."
                : "A branch named “\(same)” exists, and this Mac's disk does not tell the two apart. Pick another name."
        }
        return nil
    }

    /// Where a task's worktree goes: beside the repository, `<parent>/<name>-wt/<task>` (a bare
    /// `repo.git` gives `repo-wt`). Never inside the repository: there it would show as a new
    /// folder in its own status, and editors and file watchers would walk into it.
    nonisolated static func folder(main: String, task: String, bare: Bool) -> String {
        var name = (main as NSString).lastPathComponent
        if bare, name.hasSuffix(".git"), name.count > 4 { name.removeLast(4) }
        return (((main as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name + "-wt") as NSString).appendingPathComponent(task)
    }

    /// Claude Code's and Codex's own folders, where Termspace creates and removes nothing:
    /// ~/.claude*, ~/.codex*, and the folders CLAUDE_CONFIG_DIR and CODEX_HOME name.
    nonisolated static func forbidden(_ path: String, home: String, environment: [String: String]) -> Bool {
        let roots = [environment["CLAUDE_CONFIG_DIR"], environment["CODEX_HOME"]].compactMap { $0 }.filter { !$0.isEmpty }
        return Set([path, URL(fileURLWithPath: path).resolvingSymlinksInPath().path]).contains { p in
            [".claude", ".codex"].contains { p.hasPrefix((home as NSString).appendingPathComponent($0)) }
                || roots.contains { p == $0 || p.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }
    }

    // MARK: git's output

    struct Worktree: Equatable, Sendable {
        var path: String
        /// nil = no branch checked out (detached, or bare).
        var branch: String?
        var bare = false, locked = false, prunable = false
    }

    /// `git worktree list --porcelain -z`: the main worktree first, then the linked ones.
    nonisolated static func worktrees(_ data: Data) -> [Worktree] {
        var out: [Worktree] = []
        for field in data.split(separator: 0, omittingEmptySubsequences: false).map({ String(decoding: $0, as: UTF8.self) }) {
            if field.hasPrefix("worktree ") { out.append(Worktree(path: String(field.dropFirst(9)))); continue }
            guard !out.isEmpty else { continue }
            if field.hasPrefix("branch refs/heads/") { out[out.count - 1].branch = String(field.dropFirst(18)) }
            else if field == "bare" { out[out.count - 1].bare = true }
            else if field == "locked" || field.hasPrefix("locked ") { out[out.count - 1].locked = true }
            else if field == "prunable" || field.hasPrefix("prunable ") { out[out.count - 1].prunable = true }
        }
        return out
    }

    struct Ref: Equatable, Sendable, Hashable {
        /// The full name, `refs/heads/main` or `refs/remotes/origin/main`: what W1 is given, so it is
        /// never read as an option, a tag or a path.
        var name: String
        /// git's own words, such as "[behind 3]"; empty without an upstream.
        var track: String
        var local: Bool { name.hasPrefix("refs/heads/") }
        var short: String { String(name.dropFirst(local ? 11 : 13)) }
    }

    /// `git for-each-ref --format=%(refname)%09%(upstream:track) refs/heads refs/remotes`: local
    /// branches first, then remote-tracking ones, with each remote's HEAD dropped. (A ref name
    /// holds no tab or newline, check-ref-format rule 4.)
    nonisolated static func refs(_ data: Data) -> [Ref] {
        let all = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> Ref? in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            guard name.hasPrefix("refs/heads/") || (name.hasPrefix("refs/remotes/") && !name.hasSuffix("/HEAD")) else { return nil }
            return Ref(name: name, track: parts.count > 1 ? String(parts[1]) : "")
        }
        return all.filter(\.local) + all.filter { !$0.local }
    }

    // MARK: Commands

    nonisolated static func add(main: String, branch: String, folder: String, base: Ref) -> Command {
        // -b refuses a branch that exists (never -B, which resets it); --no-track: no upstream set from a remote base.
        Command(cwd: main, arguments: ["worktree", "add", "--no-track", "-b", branch, "--", folder, base.name])
    }
    nonisolated static func remove(main: String, folder: String) -> Command {
        Command(cwd: main, arguments: ["worktree", "remove", "--", folder])
    }
    nonisolated static func deleteBranch(main: String, branch: String) -> Command {
        Command(cwd: main, arguments: ["branch", "-d", "--", branch])
    }

    // MARK: Remove Task's look

    /// What Remove Task found, before anything is removed. The sentences come from these, never
    /// from git's English; git's own words are shown when it refuses.
    struct Removal: Sendable {
        var folder: String
        var main: String
        var repository: String
        var branch: String?
        var changed = 0, new = 0
        /// Commits only on the branch, on no other branch and no remote: "abc1234 Subject".
        var lost: [String] = []
        /// Whether `git branch -d` would delete the branch, and against what it checks.
        var merged = true
        var mergeTarget = ""
        var locked = false, submodules = false
        var ignored: [String] = []
        /// Filled in on the main thread: tabs of other workspaces in the folder, and busy tabs here.
        var otherTabs: [String] = []
        var running = 0
        /// What could not be read (git failed or ran out of time): said, and never called clean.
        var unchecked: [String] = []
        var canRemove: Bool { running == 0 }
    }

    nonisolated static func sentences(_ r: Removal) -> [String] {
        var out: [String] = []
        func n(_ count: Int, _ one: String, _ many: String) -> String { count == 1 ? "1 \(one)" : "\(count) \(many)" }
        if r.changed + r.new > 0 {
            out.append("\(n(r.changed + r.new, "file is", "files are")) not committed (\(r.changed) changed, \(r.new) new). git will not remove the folder until they are committed, stashed or deleted.")
        }
        if !r.lost.isEmpty {
            out.append("\(n(r.lost.count, "commit is", "commits are")) " + (r.branch.map { "only on \($0), on no other branch and no remote: " } ?? "on no branch and no remote (no branch is checked out here): ") + r.lost.prefix(3).joined(separator: "; ") + (r.lost.count > 3 ? "; and \(r.lost.count - 3) more." : "."))
        }
        if let b = r.branch, !r.merged { out.append("git branch -d will keep the branch \(b): it is not merged into \(r.mergeTarget).") }
        if r.locked { out.append("The worktree is locked. `git worktree unlock \(word(r.folder))` unlocks it, if you are sure.") }
        if r.submodules { out.append("It has submodules: git removes such a worktree only with --force, which Termspace never uses.") }
        if !r.ignored.isEmpty {
            out.append("Ignored files go with the folder: " + r.ignored.prefix(3).joined(separator: ", ") + (r.ignored.count > 3 ? " (and \(r.ignored.count - 3) more)." : "."))
        }
        if !r.otherTabs.isEmpty {
            out.append("\(n(r.otherTabs.count, "tab", "tabs")) in workspace “\(r.otherTabs[0])”\(Set(r.otherTabs).count > 1 ? " and others" : "") \(r.otherTabs.count == 1 ? "is" : "are") in this folder. Its shell stays, in a folder that is gone.")
        }
        if r.running > 0 { out.append("Something is running in \(n(r.running, "of this workspace's terminals", "of this workspace's terminals")). Quit it first.") }
        if !r.unchecked.isEmpty { out.append("Couldn't check " + r.unchecked.joined(separator: ", ") + ". git still refuses to remove uncommitted work, but not ignored files.") }
        if out.isEmpty { out.append("Nothing is lost: the folder is clean\(r.branch == nil ? "" : " and the branch is merged").") }
        return out
    }

    // MARK: git runs (off the main thread)

    struct Repository: Sendable {
        /// The main worktree's folder (the repository itself when bare): where every command runs.
        var main: String
        var bare: Bool
        var worktrees: [Worktree]
        var refs: [Ref]
        /// The base offered first: the focused folder's branch, else main, else master, else the first.
        var base: Ref?
        /// Filter drivers the repository's own config names: the checkout runs them.
        var filters: [String]
        var lfs: Bool
        var name: String { let n = (main as NSString).lastPathComponent; return bare && n.hasSuffix(".git") && n.count > 4 ? String(n.dropLast(4)) : n }
    }

    /// git's words, or a sentence of ours when git could not start or ran too long.
    nonisolated static func output(_ result: (status: Int32, output: Data, timedOut: Bool, truncated: Bool)?) -> String {
        guard let result else { return "git could not start." }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// R1 and R2: the repository `folder` is in, its worktrees and its branches. A failure is the
    /// sentence the alert shows.
    nonisolated static func repository(at folder: String) -> Result<Repository, Failure> {
        guard GitChanges.executable != nil else { return .failure(Failure(noGit)) }
        guard let list = GitChanges.run(["worktree", "list", "--porcelain", "-z"], in: folder), list.status == 0, !list.timedOut,
              let first = worktrees(list.output).first else {
            return .failure(Failure("“\((folder as NSString).lastPathComponent)” is not in a git repository. New Task needs a local git repository."))
        }
        let all = worktrees(list.output)
        guard let listed = GitChanges.run(["for-each-ref", "--format=%(refname)%09%(upstream:track)", "refs/heads", "refs/remotes"], in: first.path),
              listed.status == 0, !listed.timedOut else { return .failure(Failure("git could not list the branches.\n\n" + output(GitChanges.run(["for-each-ref"], in: first.path, errors: true)))) }
        let refs = refs(listed.output)
        let here = GitInfo.branch(at: folder)
        let wanted: [String] = [here.map { "refs/heads/\($0)" }, "refs/heads/main", "refs/heads/master"].compactMap { $0 }
        let base: Ref? = wanted.lazy.compactMap { name in refs.first { $0.name == name } }.first ?? refs.first
        var filters: [String] = []
        if let config = GitChanges.run(["config", "--show-scope", "-z", "--name-only", "--get-regexp", "^filter\\."], in: first.path), !config.timedOut {
            filters = GitChanges.filterDrivers(config.output).sorted()
        }
        let lfs = FileManager.default.fileExists(atPath: (first.path as NSString).appendingPathComponent(first.bare ? "lfs" : ".git/lfs"))
        return .success(Repository(main: first.path, bare: first.bare, worktrees: all, refs: refs, base: base, filters: filters, lfs: lfs))
    }

    struct Failure: Error, Sendable {
        var message: String
        init(_ message: String) { self.message = message }
    }

    nonisolated static let noGit = "No git on this Mac (Xcode's command line tools or Homebrew's). Termspace does not install one."

    /// W1. nil = done; otherwise what to tell the user.
    nonisolated static func create(_ c: Command) -> String? {
        // A checkout can take minutes: the reads' 5 s would cut it in half.
        guard let result = GitChanges.run(c.arguments, in: c.cwd, timeout: 600, errors: true) else { return "git could not start." }
        if result.timedOut { return "git worktree add did not finish in 10 minutes and was stopped. It may have left the branch and part of the folder; `git worktree list` in the repository shows what is there." }
        return result.status == 0 ? nil : output(result)
    }

    /// W2 or W3. nil = done; otherwise git's words.
    nonisolated static func perform(_ c: Command) -> String? {
        guard let result = GitChanges.run(c.arguments, in: c.cwd, timeout: 60, errors: true) else { return "git could not start." }
        if result.timedOut { return "git did not finish in a minute and was stopped." }
        return result.status == 0 ? nil : output(result)
    }

    /// R3–R7: the linked worktree `folder` is in, and what removing it would lose. A main checkout,
    /// a submodule or no repository is a failure (Remove Task is never offered for those).
    /// `home` and `environment` are the real ones; the self-test passes its own.
    nonisolated static func look(removing folder: String, home: String = NSHomeDirectory(),
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> Result<Removal, Failure> {
        guard GitChanges.executable != nil else { return .failure(Failure(noGit)) }
        guard let list = GitChanges.run(["worktree", "list", "--porcelain", "-z"], in: folder), list.status == 0, !list.timedOut else {
            return .failure(Failure("This workspace's folder is not in a git repository."))
        }
        let all = worktrees(list.output)
        let real = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
        let here = real(folder)
        // The nearest worktree holding the folder (a nested one beats the main).
        let holding = all.enumerated().filter { here == real($0.element.path) || here.hasPrefix(real($0.element.path) + "/") }
            .max { real($0.element.path).count < real($1.element.path).count }
        guard let main = all.first, let (index, tree) = holding, index > 0 else {
            return .failure(Failure("This workspace's folder is the repository's main checkout, not a task's worktree. Remove Task removes only linked worktrees."))
        }
        if [tree.path, main.path].contains(where: { forbidden($0, home: home, environment: environment) }) {
            return .failure(Failure("Termspace removes nothing under ~/.claude*, ~/.codex*, CLAUDE_CONFIG_DIR or CODEX_HOME, and this worktree or its repository is there."))
        }
        var r = Removal(folder: tree.path, main: main.path, repository: Repository(main: main.path, bare: main.bare, worktrees: [], refs: [], filters: [], lfs: false).name,
                        branch: tree.branch, locked: tree.locked)
        // git refuses without --force only for populated submodules, whatever .gitmodules says: a
        // modules folder in the worktree's git folder, or a gitlink checked out (its folder has a .git).
        let gitDir = GitChanges.run(["rev-parse", "--absolute-git-dir"], in: tree.path)
        let staged = GitChanges.run(["ls-files", "-z", "--stage"], in: tree.path, limit: 64 << 20)
        if let gitDir, gitDir.status == 0, !gitDir.timedOut, let dir = GitChanges.topLevel(gitDir.output),
           let staged, staged.status == 0, !staged.timedOut, !staged.truncated {
            let links = staged.output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { $0.hasPrefix("160000 ") }
                .compactMap { $0.split(separator: "\t", maxSplits: 1).last.map(String.init) }
            r.submodules = FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("modules"))
                || links.contains { FileManager.default.fileExists(atPath: ((tree.path as NSString).appendingPathComponent($0) as NSString).appendingPathComponent(".git")) }
        } else { r.unchecked.append("whether it has populated submodules") }
        // A read that fails or runs out of time is "not checked", said so, and never counted as clean.
        func lines(_ result: (status: Int32, output: Data, timedOut: Bool, truncated: Bool)?) -> [String]? {
            guard let result, result.status == 0, !result.timedOut, !result.truncated else { return nil }
            return String(decoding: result.output, as: UTF8.self).split(separator: "\n").map { $0.replacingOccurrences(of: "\t", with: " ") }
        }
        let log = ["log", "--no-show-signature", "--max-count=100", "--format=%h%x09%s"]
        if case .repository(let status) = GitChanges.look(at: tree.path, counts: false), !status.listCut {
            r.new = status.files.filter { $0.area == .untracked }.count
            r.changed = Set(status.files.filter { $0.area != .untracked }.map(\.path)).count
            if let b = tree.branch {
                let head = main.branch.map { "\($0) (checked out in \(r.repository))" } ?? "the HEAD of \(r.repository)"
                func isAncestor(of into: String) -> (status: Int32, output: Data, timedOut: Bool, truncated: Bool)? {
                    GitChanges.run(["merge-base", "--is-ancestor", "refs/heads/\(b)", into], in: main.path)
                }
                // Exactly what -d checks: merged into the upstream, else into HEAD where it runs (the main worktree).
                // An upstream that no longer resolves (its remote branch deleted after a merge) falls back to HEAD, as git does.
                var merge = status.upstream == nil ? nil : isAncestor(of: "\(b)@{upstream}")
                r.mergeTarget = status.upstream.map { "its upstream \($0)" } ?? head
                if merge.map({ !$0.timedOut && $0.status != 0 && $0.status != 1 }) ?? true { merge = isAncestor(of: "HEAD"); r.mergeTarget = head }
                r.merged = merge?.status == 0 && merge?.timedOut == false
                if merge.map({ $0.timedOut || ($0.status != 0 && $0.status != 1) }) ?? true { r.unchecked.append("whether the branch is merged") }
                if let found = lines(GitChanges.run(log + ["refs/heads/\(b)", "--not", "--exclude=\(b)", "--branches", "--remotes", "--"], in: main.path)) { r.lost = found }
                else { r.unchecked.append("which commits are only on the branch") }
            } else if let found = lines(GitChanges.run(log + ["HEAD", "--not", "--branches", "--remotes", "--"], in: tree.path)) {
                // No branch checked out (detached, or mid-rebase): its commits go with the folder's HEAD.
                r.lost = found
            } else { r.unchecked.append("which commits are on no branch") }
        } else {
            r.merged = false
            r.unchecked.append("the uncommitted files")
        }
        if let ignored = GitChanges.run(["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"], in: tree.path),
           ignored.status == 0, !ignored.timedOut, !ignored.truncated {
            r.ignored = ignored.output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        } else { r.unchecked.append("the ignored files that go with the folder") }
        return .success(r)
    }
}

// MARK: - Checks

extension NewTask {
    /// The rules, the parsers and the exact commands, on made-up values. Runs no git
    /// (`SelfTest.runNewTask` runs the real thing). Empty = all good.
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }

        let long = String(repeating: "a", count: 64)
        expect(["fix-receipts", "a.b_c-1", long].allSatisfy { taskNameProblem($0) == nil }, "taskName.accepts")
        let badNames = ["", "-x", ".x", "a b", "a/b", "a..b", "x.", "x.lock", long + "a", "é"]
        expect(badNames.allSatisfy { taskNameProblem($0) != nil }, "taskName.refuses: \(badNames.filter { taskNameProblem($0) == nil })")

        let badBranches = ["", "-x", "a..b", "a b", "a~b", "a^b", "a:b", "a?b", "a*b", "a[b", "a\\b", "/a", "a/", "a//b", "a/.b", "a.lock", "a/b.lock/c", "a.", "a@{b", "@", "HEAD", "a\tb", "a\u{7f}b"]
        expect(badBranches.allSatisfy { branchProblem($0, existing: []) != nil }, "branch.rules refuses: \(badBranches.filter { branchProblem($0, existing: []) == nil })")
        let goodBranches = ["feat/new-task", "fix-1.2", "a@b", "user/x_y"]
        expect(goodBranches.allSatisfy { branchProblem($0, existing: []) == nil }, "branch.rules accepts: \(goodBranches.filter { branchProblem($0, existing: []) != nil })")
        expect(branchProblem("main", existing: ["main"])?.contains("already exists") == true && branchProblem("Main", existing: ["main"])?.contains("does not tell") == true
               && branchProblem("main2", existing: ["main"]) == nil, "branch.exists")

        expect(folder(main: "/u/code/termspace", task: "t", bare: false) == "/u/code/termspace-wt/t"
               && folder(main: "/u/code/repo.git", task: "t", bare: true) == "/u/code/repo-wt/t"
               && folder(main: "/u/a b", task: "t", bare: false) == "/u/a b-wt/t"
               && !folder(main: "/u/code/termspace", task: "t", bare: false).hasPrefix("/u/code/termspace/"), "folder.sibling")

        let env = ["CLAUDE_CONFIG_DIR": "/w/cc", "CODEX_HOME": "/w/cx"]
        expect(["/h/.claude", "/h/.claude-work/x", "/h/.codex/x", "/w/cc", "/w/cc/sub", "/w/cx/y"].allSatisfy { forbidden($0, home: "/h", environment: env) }
               && !forbidden("/h/code/claude-tools", home: "/h", environment: env) && !forbidden("/w/ccc", home: "/h", environment: env), "folder.agentConfig")

        let list = ["worktree /r/repo.git", "bare", "", "worktree /r/wt a", "HEAD 0123", "branch refs/heads/feat/x", "",
                    "worktree /r/det", "HEAD 0123", "detached", "", "worktree /r/lk", "HEAD 0123", "branch refs/heads/l", "locked moving disk", "",
                    "worktree /r/pr", "HEAD 0123", "branch refs/heads/p", "prunable gitdir file points to non-existent location", "",
                    "worktree /r/new\nline", "HEAD 0123", "branch refs/heads/n", ""].joined(separator: "\0")
        let trees = worktrees(Data(list.utf8))
        expect(trees == [Worktree(path: "/r/repo.git", bare: true), Worktree(path: "/r/wt a", branch: "feat/x"), Worktree(path: "/r/det"),
                         Worktree(path: "/r/lk", branch: "l", locked: true), Worktree(path: "/r/pr", branch: "p", prunable: true),
                         Worktree(path: "/r/new\nline", branch: "n")], "worktrees.parse: \(trees)")

        let parsed = refs(Data("refs/remotes/origin/HEAD\t\nrefs/remotes/origin/main\t\nrefs/heads/main\t[behind 3]\nrefs/heads/feat/x\t\n".utf8))
        expect(parsed.map(\.short) == ["main", "feat/x", "origin/main"] && parsed[0].track == "[behind 3]", "refs.parse: \(parsed)")

        let local = Ref(name: "refs/heads/main", track: ""), remote = Ref(name: "refs/remotes/origin/main", track: "")
        let a = add(main: "/r/m", branch: "t", folder: "/r/m-wt/t", base: local)
        expect(a.cwd == "/r/m" && a.arguments == ["worktree", "add", "--no-track", "-b", "t", "--", "/r/m-wt/t", "refs/heads/main"]
               && add(main: "/r/m", branch: "t", folder: "/f", base: remote).arguments.last == "refs/remotes/origin/main", "argv.add: \(a.arguments)")
        let rm = remove(main: "/r/m", folder: "/r/m-wt/t"), del = deleteBranch(main: "/r/m", branch: "t")
        expect(rm.arguments == ["worktree", "remove", "--", "/r/m-wt/t"] && del.arguments == ["branch", "-d", "--", "t"], "argv.remove")
        let every = [a, rm, del].flatMap(\.arguments)
        expect(!every.contains { ["--force", "-f", "-D", "-B", "fetch", "pull", "push", "clone", "ls-remote"].contains($0) }, "argv.never: no force and no network command")
        let set = Dictionary(GitChanges.setVariables, uniquingKeysWith: { a, _ in a })
        expect(GitChanges.safety.contains("core.hooksPath=/dev/null") && GitChanges.safety.contains("protocol.allow=never")
               && set["GIT_ALLOW_PROTOCOL"] == "" && set["GIT_TERMINAL_PROMPT"] == "0" && set["GIT_LFS_SKIP_SMUDGE"] == "1", "argv.noNetwork")

        expect(word("=fix") == "'=fix'" && word("feat/x") == "feat/x", "word: a leading = is quoted (zsh expands it)")
        let odd = Command(cwd: "/r/it's $HOME", arguments: ["worktree", "remove", "--", "/r/a b'$x"])
        let exact = exactLine(odd, git: "/usr/bin/git")
        expect(display(odd) == "git worktree remove -- '/r/a b'\\''$x'", "display.isRun: \(display(odd))")
        expect(exact.hasPrefix("cd '/r/it'\\''s $HOME' && env ") && exact.hasSuffix((["/usr/bin/git"] + GitChanges.safety + odd.arguments).map(word).joined(separator: " "))
               && exact.contains("GIT_LFS_SKIP_SMUDGE=1"), "display.exactLine: \(exact)")

        var r = Removal(folder: "/r/m-wt/t", main: "/r/m", repository: "m", branch: "t")
        expect(sentences(r) == ["Nothing is lost: the folder is clean and the branch is merged."], "removal.clean: \(sentences(r))")
        r.changed = 2; r.new = 1
        expect(sentences(r).first?.contains("3 files are not committed (2 changed, 1 new)") == true, "removal.dirty")
        r = Removal(folder: "/r/m-wt/t", main: "/r/m", repository: "m", branch: "t", lost: ["a1 One", "b2 Two"], merged: false, mergeTarget: "main (checked out in m)")
        expect(sentences(r).joined().contains("2 commits are only on t") && sentences(r).joined().contains("a1 One; b2 Two")
               && sentences(r).joined().contains("not merged into main (checked out in m)"), "removal.lost: \(sentences(r))")
        r = Removal(folder: "/r/m-wt/t", main: "/r/m", repository: "m", branch: "t", locked: true, submodules: true, ignored: ["a/", "b", "c", "d", "e"])
        expect(sentences(r).joined().contains("locked") && sentences(r).joined().contains("submodules") && sentences(r).joined().contains("a/, b, c (and 2 more)"), "removal.other: \(sentences(r))")
        var detached = Removal(folder: "/r/m-wt/t", main: "/r/m", repository: "m", branch: nil, lost: ["c3 Three"])
        expect(sentences(detached).joined().contains("1 commit is on no branch") && !sentences(detached).joined().contains("Nothing is lost"), "removal.detached: \(sentences(detached))")
        detached.lost = []; detached.unchecked = ["the uncommitted files"]
        expect(sentences(detached).joined().contains("Couldn't check the uncommitted files") && !sentences(detached).joined().contains("Nothing is lost"), "removal.unchecked: \(sentences(detached))")
        r.running = 1
        expect(!r.canRemove && sentences(r).last?.contains("Quit it first") == true, "removal.running")
        return failed
    }
}
