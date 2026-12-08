import Foundation

/// Reads which git branch a folder is on, straight from git's own files. It never runs `git` and
/// never writes, so it is safe to call for any folder the user opens.
enum GitInfo {
    /// The branch checked out in the repository `directory` belongs to. With no branch checked out
    /// ("detached") it is the first 7 characters of the commit. nil = no repository, or one that
    /// can't be read. Nothing is remembered between calls: the user can switch branch at any time.
    /// Reads a few small files on the caller's thread, which can stall on a slow network disk:
    /// the app asks through `GitBranches`, which calls this in the background.
    static func branch(at directory: String) -> String? { gitDir(at: directory)?.path.flatMap(head) }

    /// The git folder of the repository `directory` is in, and whether it came from a ".git" file
    /// (a linked worktree or a submodule). `path` nil = the nearest ".git" can't be read.
    private static func gitDir(at directory: String) -> (path: String?, linked: Bool)? {
        // "~" is expanded and links are followed, so the walk goes up the real folders, as git's does.
        var dir = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath).resolvingSymlinksInPath().path
        for _ in 0..<40 {
            let dotGit = (dir as NSString).appendingPathComponent(".git")
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: dotGit, isDirectory: &isFolder) {
                // The nearest ".git" decides. When it can't be read the answer is "not known",
                // never the branch of some other repository further up.
                return isFolder.boolValue ? (Optional(dotGit), false) : (linkedGitDir(in: dotGit, of: dir), true)
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { return nil } // the top of the disk
            dir = parent
        }
        return nil
    }

    /// Worktrees and submodules have a ".git" file instead of a folder. It names the real git
    /// folder: "gitdir: <path>", and a relative path starts from the folder the file is in.
    /// A repository's files are whatever someone put in that folder: its `.git` file and HEAD
    /// are a line each, so anything bigger, or not a plain file, is not read (see `boundedFile`).
    private static let largestGitFile = 64 * 1024

    private static func linkedGitDir(in file: String, of folder: String) -> String? {
        guard let text = boundedText(at: file, limit: largestGitFile) else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("gitdir:") else { return nil }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if path.isEmpty { return nil }
        return path.hasPrefix("/") ? path : (folder as NSString).appendingPathComponent(path)
    }

    /// The repository a linked worktree in `directory` belongs to: the name of its main checkout's
    /// folder (a bare `repo.git` gives "repo"), from the "commondir" file git keeps in the
    /// worktree's git folder. nil for a main checkout, and for a submodule (it has no commondir).
    static func mainRepository(of directory: String) -> String? {
        guard let found = gitDir(at: directory), found.linked, let gitDir = found.path,
              let text = boundedText(at: (gitDir as NSString).appendingPathComponent("commondir"), limit: largestGitFile) else { return nil }
        let line = text.trimmingCharacters(in: .newlines)
        if line.isEmpty { return nil }
        var common = ((line.hasPrefix("/") ? line : (gitDir as NSString).appendingPathComponent(line)) as NSString).standardizingPath
        if (common as NSString).lastPathComponent == ".git" { common = (common as NSString).deletingLastPathComponent }
        let name = (common as NSString).lastPathComponent
        return name.hasSuffix(".git") && name.count > 4 ? String(name.dropLast(4)) : name.isEmpty ? nil : name
    }

    private static func head(in gitDir: String) -> String? {
        guard let text = boundedText(at: (gitDir as NSString).appendingPathComponent("HEAD"), limit: largestGitFile) else { return nil }
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "ref: refs/heads/"
        if head.hasPrefix(prefix) {
            // Everything after the prefix is the name: branch names may contain slashes.
            let name = String(head.dropFirst(prefix.count))
            // ".invalid" is a placeholder git writes when the real answer is in a "reftable" store.
            // ponytail: that store is not read, so such a repository shows no branch.
            return name.isEmpty || name == ".invalid" ? nil : name
        }
        // No branch checked out: HEAD is the commit's id itself.
        return head.count >= 7 && head.allSatisfy { $0.isASCII && $0.isHexDigit } ? String(head.prefix(7)) : nil
    }

    /// Builds small fake repositories inside `tmp` and reads them back. Returns what went wrong,
    /// one line each; empty = all good. `tmp` must not be inside a repository itself.
    static func selfCheck(in tmp: URL) -> [String] {
        var failures: [String] = []
        func make(_ path: String, _ text: String? = nil) {
            let url = tmp.appendingPathComponent(path)
            do {
                try FileManager.default.createDirectory(at: text == nil ? url : url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text?.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                failures.append("could not create \(path): \(error.localizedDescription)")
            }
        }
        func expect(_ what: String, _ path: String, _ want: String?) {
            let got = branch(at: tmp.appendingPathComponent(path).path)
            if got != want { failures.append("\(what): expected \(want ?? "nil"), got \(got ?? "nil")") }
        }

        make("normal/.git/HEAD", "ref: refs/heads/main\n")
        make("normal/a/b/c")
        // A worktree inside the normal repository, on its own branch: reading the wrong HEAD shows.
        make("normal/wt/.git", "gitdir: ../.git/worktrees/wt\n")
        make("normal/.git/worktrees/wt/HEAD", "ref: refs/heads/wt-branch\n")
        make("slash/.git/HEAD", "ref: refs/heads/feature/receipts\n")
        make("absolute/.git", "gitdir: \(tmp.appendingPathComponent("slash/.git").path)\n")
        make("detached/.git/HEAD", "0123abcdef0123abcdef0123abcdef0123abcdef\n")
        make("broken/.git/HEAD", "not a git head\n")
        make("none/a")

        // A pipe left as HEAD must not hold the reader, and a HEAD far bigger than a real one
        // is not loaded (this one would read as "main" if it were).
        make("pipe/.git")
        if mkfifo(tmp.appendingPathComponent("pipe/.git/HEAD").path, 0o600) != 0 { failures.append("could not make a pipe for HEAD") }
        make("huge/.git/HEAD", "ref: refs/heads/main\n" + String(repeating: "\n", count: largestGitFile))
        let began = Date()
        expect("HEAD that is a pipe", "pipe", nil)
        if Date().timeIntervalSince(began) > 0.5 { failures.append("a pipe as HEAD held the reader up") }
        expect("HEAD far bigger than a real one", "huge", nil)
        let plain = tmp.appendingPathComponent("slash/.git/HEAD").path, link = tmp.appendingPathComponent("link-to-head").path
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: plain)
        if boundedFile(at: link, limit: 64) == nil || boundedFile(at: link, limit: 64, followLinks: false) != nil
            || boundedFile(at: plain, limit: 8) != nil || boundedFile(at: tmp.path, limit: 64) != nil || boundedFile(at: plain + ".none", limit: 64) != nil {
            failures.append("boundedFile: a link is followed only when asked; a file over the limit, a folder and a missing file give nothing")
        }

        expect("normal repository", "normal", "main")
        expect("subfolder deep inside a repository", "normal/a/b/c", "main")
        expect("worktree file with a relative path", "normal/wt", "wt-branch")
        expect("branch name with a slash", "slash", "feature/receipts")
        expect("worktree file with an absolute path", "absolute", "feature/receipts")
        expect("detached HEAD", "detached", "0123abc")
        expect("unreadable HEAD", "broken", nil)
        expect("no repository (is the test folder itself inside one?)", "none/a", nil)

        // The repository a worktree belongs to: a submodule's ".git" file (no commondir) and a main checkout have none.
        make("normal/.git/worktrees/wt/commondir", "../..\n")
        make("bare.git/worktrees/bw/HEAD", "ref: refs/heads/b\n")
        make("bare.git/worktrees/bw/commondir", "../..\n")
        make("bw/.git", "gitdir: \(tmp.appendingPathComponent("bare.git/worktrees/bw").path)\n")
        make("normal/.git/modules/sub/HEAD", "ref: refs/heads/main\n")
        make("normal/sub/.git", "gitdir: ../.git/modules/sub\n")
        for (path, want) in [("normal/wt", "normal"), ("normal/sub", nil), ("normal", nil), ("normal/a/b", nil), ("bw", "bare")] as [(String, String?)] {
            let got = mainRepository(of: tmp.appendingPathComponent(path).path)
            if got != want { failures.append("main repository of \(path): expected \(want ?? "nil"), got \(got ?? "nil")") }
        }
        return failures
    }
}

/// The branch of every folder the app shows one for (a sidebar row, a pane header's chip). The
/// main thread only ever looks here; the files are read in the background, so a folder on a slow
/// disk can't stall the window.
@MainActor
final class GitBranches {
    static let shared = GitBranches()
    /// A read found a branch other than the one known for its folder. Called on the main thread.
    var onChange: (() -> Void)?
    // ponytail: every folder a shell has been in keeps its entry here (two short strings).
    // Drop the ones no tab is in if a very long session ever shows up in memory.
    private var branches: [String: String] = [:]
    /// The repository each folder's linked worktree belongs to (see `GitInfo.mainRepository`).
    private var repositories: [String: String] = [:]
    private var reading: Set<String> = [], askedAgain: Set<String> = []
    /// How a folder's branch is read (off the main thread). A test puts a slow reader here.
    var read: @Sendable (String) -> String? = { GitInfo.branch(at: $0) }

    /// What the last read of this folder found. nil = no branch there, or not read yet. Never
    /// touches the disk, so it is safe on any path, however often: `reload` does the reading.
    func known(_ directory: String) -> String? { branches[directory] }
    /// What the last read found for the folder's worktree: its repository's name, or nil (a main
    /// checkout, no repository, or not read yet). Never touches the disk.
    func repository(_ directory: String?) -> String? { directory.flatMap { repositories[$0] } }

    /// Reads the folder's branch again, off the main thread; `onChange` follows if it differs.
    /// Call it where a folder or its branch can have changed: a shell's prompt, a tab or
    /// workspace coming to the front, the app coming back from another one.
    /// One read of a folder at a time. A request that arrives during it may be about a branch
    /// switched after that read looked, so one more read follows it.
    func reload(_ directory: String) {
        guard reading.insert(directory).inserted else { askedAgain.insert(directory); return }
        let read = read
        Task.detached(priority: .utility) { [weak self] in
            let branch = read(directory), repository = GitInfo.mainRepository(of: directory)
            await self?.finish(directory, branch, repository)
        }
    }

    private func finish(_ directory: String, _ branch: String?, _ repository: String?) {
        reading.remove(directory)
        if askedAgain.remove(directory) != nil { reload(directory) }
        guard branches[directory] != branch || repositories[directory] != repository else { return }
        branches[directory] = branch
        repositories[directory] = repository
        onChange?()
    }
}
