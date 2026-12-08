import AppKit
import Carbon
import TerminalAdapter
import UniformTypeIdentifiers

/// Drives the real app the way a user would, without Accessibility or Screen Recording
/// permission: synthetic key and mouse events go through the real event queue (key equivalents,
/// event monitors, the surface's keyDown/IME path), and results are read back from the shell
/// (files it writes), from libghostty (viewport text, rendered frames) and from the model.
///
/// Run with `scripts/selftest.sh`, which also checks that no shell outlives the app.
/// A run only passes when report.json says complete and every expected check ran and passed.
@MainActor
final class SelfTest {
    let dir: URL
    private var results: [[String: Any]] = []
    private var info: [String: String] = [:]
    /// How many byte readers have run (see `bytes`); each one announces itself with its own word.
    private var readers = 0
    /// Number of checks a full run records. A scenario that silently stops early fails the run.
    static let expectedChecks = 262
    /// The same for the runner's second launch (`runRestored`).
    static let expectedRestoreChecks = 25

    /// Remote tabs must never reach a real server from a test: this stand-in for ssh records how
    /// it was called and returns. Called before anything can build an ssh command (a restored
    /// layout does so at launch). Returns its path.
    static func installFakeSSH(in dir: URL) -> String {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fake = dir.appendingPathComponent("fake-ssh")
        try? "#!/bin/sh\necho \"$* TERM=$TERM LC_TERMSPACE=$LC_TERMSPACE\" > '\(dir.path)/ssh-args.txt'\n".write(to: fake, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        return fake.path
    }

    /// Claude Code and Codex must never run from a test either: a restored tab's resume line names
    /// these stand-ins, which record where they ran, the two config variables and their arguments,
    /// and return. Called before the store is made. Returns their paths.
    static func installFakeAI(in dir: URL) -> (claude: String, codex: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let paths = ["claude", "codex"].map { name in
            let fake = dir.appendingPathComponent("fake-\(name)")
            try? "#!/bin/sh\necho \"$(pwd -P)|$CLAUDE_CONFIG_DIR|$CODEX_HOME|$*\" > '\(dir.path)/\(name)-args.txt'\n".write(to: fake, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            return fake.path
        }
        return (paths[0], paths[1])
    }

    /// Stubs named claude and codex, put first on every test shell's PATH, so a bare name never
    /// reaches the user's real programs: each writes `real-ai-ran.txt` and fails. Returns their folder.
    static func installAIStubs(in dir: URL) -> String {
        let stubs = dir.appendingPathComponent("no-real-ai", isDirectory: true)
        try? FileManager.default.createDirectory(at: stubs, withIntermediateDirectories: true)
        for name in ["claude", "codex"] {
            let stub = stubs.appendingPathComponent(name)
            try? "#!/bin/sh\necho \"$0 $*\" >> '\(dir.path)/real-ai-ran.txt'\nexit 1\n".write(to: stub, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
        return stubs.path
    }

    /// A stand-in named ssh in that folder, so an `ssh` typed in a test shell (the checks of the
    /// shell function, README "A plain ssh typed in a tab") never reaches the real one or a server:
    /// like `fake-ssh` it records its arguments, TERM and LC_TERMSPACE, in `plain-ssh.txt`, and
    /// returns. The line starts with the number of arguments, so one split or joined shows.
    /// Returns its path.
    @discardableResult
    static func installSSHStub(in dir: URL, stubs: String) -> String {
        let stub = URL(fileURLWithPath: stubs).appendingPathComponent("ssh")
        try? "#!/bin/sh\necho \"$# $* TERM=$TERM LC_TERMSPACE=$LC_TERMSPACE\" > '\(dir.path)/plain-ssh.txt'\n".write(to: stub, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return stub.path
    }

    static var requestedDir: URL? {
        ProcessInfo.processInfo.environment["TERMSPACE_SELFTEST"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    init(dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for stale in ["report.json", "hang.txt", "pids.txt", "lasttab.txt"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(stale)) }
        // For the runner: when the watchdog reports a hang, it samples this process.
        try? "\(getpid())".write(to: dir.appendingPathComponent("app.pid"), atomically: true, encoding: .utf8)
        Self.startWatchdog(dir: dir)
        // If a background run ever becomes the active app, the report says after which check.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.note("becameActive", "after check \(self.results.count): \(self.results.last?["name"] as? String ?? "none")")
            }
        }
    }

    /// Fails the run instead of letting it hang: main thread unresponsive for 15 s (e.g. a deadlock
    /// while freeing a surface), or the whole run past 240 s (e.g. stuck behind a modal panel).
    /// The last report.json stays with complete=false.
    nonisolated static func startWatchdog(dir: URL) {
        final class Beat: @unchecked Sendable {
            private let lock = NSLock()
            private var last = Date()
            func touch() { lock.lock(); last = Date(); lock.unlock() }
            var age: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(last) }
        }
        let beat = Beat(), started = Date()
        let thread = Thread {
            while true {
                DispatchQueue.main.async { beat.touch() }
                Thread.sleep(forTimeInterval: 1)
                let reason = beat.age > 15 ? "main thread unresponsive for \(Int(beat.age)) s"
                    : Date().timeIntervalSince(started) > 240 ? "run exceeded 240 s" : nil
                if let reason {
                    try? reason.write(to: dir.appendingPathComponent("hang.txt"), atomically: true, encoding: .utf8)
                    Thread.sleep(forTimeInterval: 20) // time for an outside `sample <pid>`
                    _exit(3)
                }
            }
        }
        thread.start()
    }

    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        results.append(["name": name, "ok": ok, "detail": detail])
        NSLog("[SelfTest] %@ %@ %@", ok ? "PASS" : "FAIL", name, detail)
        write(complete: false) // keep report.json current, so a hang still leaves the last result
    }

    func note(_ key: String, _ value: String) { info[key] = value }

    /// Final report. `complete` only here, and only with the expected number of checks.
    func finish(expected: Int = SelfTest.expectedChecks) {
        check("all \(expected) expected checks ran", results.count == expected, "ran \(results.count)")
        write(complete: true)
    }

    func write(complete: Bool) {
        let report: [String: Any] = ["complete": complete, "passed": complete && results.allSatisfy { $0["ok"] as? Bool == true },
                                     "checks": results, "info": info]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("report.json"))
        }
    }

    /// Polls `condition` on the main run loop until it holds or `timeout` passes.
    func wait(_ timeout: TimeInterval, poll: Duration = .milliseconds(100), _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: poll)
        }
        return condition()
    }

    /// Types `text` as US-layout key presses (real key codes, shift where needed).
    func type(_ text: String, in window: NSWindow) {
        let missing = text.filter { Self.usKey($0) == nil }
        if !missing.isEmpty { check("test can type every character", false, "no key for \(String(Set(missing)))") }
        for ch in text {
            guard let (code, shift) = Self.usKey(ch) else { continue }
            post(code, chars: String(ch), flags: shift ? [.shift] : [], in: window)
        }
    }

    /// A key-down/key-up pair through the real event queue (key equivalents, monitors, IME).
    /// `unmodified` = what the key gives without Control and Option, where that is not `chars`
    /// (Ctrl+C is the character 0x03 on the key "c", Option+P is "π" on the key "p"). `repeating` =
    /// the key-down is a held key's repeat.
    func post(_ code: UInt16, chars: String, unmodified: String? = nil, flags: NSEvent.ModifierFlags = [], repeating: Bool = false, in window: NSWindow) {
        // As in a real event, Shift stays in "charactersIgnoringModifiers". Menu shortcuts match on
        // it: a lower-case letter there reads as the unshifted shortcut (Cmd+Shift+W as Cmd+W).
        let unmodified = unmodified ?? (flags.contains(.shift) ? chars : chars.lowercased())
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            if let ev = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, characters: chars, charactersIgnoringModifiers: unmodified,
                                         isARepeat: repeating && kind == .keyDown, keyCode: code) {
                NSApp.postEvent(ev, atStart: false)
            }
        }
    }

    /// Cmd+<key> as a user would press it.
    func command(_ ch: Character, in window: NSWindow) {
        guard let (code, _) = Self.usKey(ch) else { check("test can type every character", false, "no key for \(ch)"); return }
        post(code, chars: String(ch), flags: [.command], in: window)
    }

    /// Ctrl+<key> as a user would press it: the event carries the control character.
    func control(_ ch: Character, in window: NSWindow) {
        guard let (code, _) = Self.usKey(ch), let ascii = ch.asciiValue else { check("test can type every character", false, "no key for Ctrl+\(ch)"); return }
        post(code, chars: String(UnicodeScalar(ascii & 0x1f)), unmodified: String(ch), flags: [.control], in: window)
    }

    /// Runs `cmd` in the focused terminal and waits for it to write `file` in our dir.
    func runInShell(_ cmd: String, expecting file: String, in window: NSWindow) async -> String? {
        let url = dir.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: url)
        type(cmd + "\r", in: window)
        _ = await wait(5) { FileManager.default.fileExists(atPath: url.path) }
        try? await Task.sleep(for: .milliseconds(150))
        return try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `runInShell` typed into a tab's own terminal: a window that is not key gets no posted
    /// typing while the app is not active (AppKit sends it to its key window, not the event's).
    func runInShell(_ cmd: String, expecting file: String, of tab: Tab) async -> String? {
        let url = dir.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: url)
        tab.surface.type(cmd, run: true)
        _ = await wait(5) { FileManager.default.fileExists(atPath: url.path) }
        try? await Task.sleep(for: .milliseconds(150))
        return try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var pids: [String] = []
    /// The shell PID of the focused tab, recorded for the outer orphan check.
    func shellPID(_ name: String, in window: NSWindow) async -> String? {
        let pid = await runInShell("echo $$ > '\(dir.path)/pid-\(name).txt'", expecting: "pid-\(name).txt", in: window)
        if let pid {
            pids.append(pid)
            try? pids.joined(separator: "\n").write(to: dir.appendingPathComponent("pids.txt"), atomically: true, encoding: .utf8)
        }
        return pid
    }

    /// `shellPID` for a tab that may not have the keyboard (or whose workspace is hidden): typed
    /// into its own terminal.
    func shellPID(_ name: String, of tab: Tab) async -> String? {
        let url = dir.appendingPathComponent("pid-\(name).txt")
        try? FileManager.default.removeItem(at: url)
        tab.surface.type("echo $$ > '\(url.path)'", run: true)
        _ = await wait(5) { FileManager.default.fileExists(atPath: url.path) }
        try? await Task.sleep(for: .milliseconds(150))
        guard let pid = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        pids.append(pid)
        try? pids.joined(separator: "\n").write(to: dir.appendingPathComponent("pids.txt"), atomically: true, encoding: .utf8)
        return pid
    }

    /// Whether the app's layout file on disk holds the Claude Code stand-in's session. Read
    /// without `LayoutFile.load`, which would move a file it can't read aside.
    func claudeSessionOnDisk(_ app: AppDelegate) -> Bool {
        guard let file = app.layoutFile, let data = boundedFile(at: file.path, limit: largestOwnFile),
              let layout = try? JSONDecoder().decode(SavedLayout.self, from: data) else { return false }
        return savedAIs(layout).contains { $0.tool == .claude && $0.id == ClaudeSessions.fixtureSession }
    }

    /// The AI sessions a saved arrangement holds, in reading order.
    func savedAIs(_ layout: SavedLayout) -> [SavedAISession] {
        func of(_ node: SavedNode) -> [SavedAISession] {
            switch node {
            case .group(let tabs, _): tabs.compactMap(\.ai)
            case .split(_, _, let first, let second): of(first) + of(second)
            }
        }
        return layout.windows.flatMap(\.workspaces).flatMap { of($0.root) }
    }
    func savedAIs(_ window: SavedWindow) -> [SavedAISession] { savedAIs(SavedLayout(workspaces: window.workspaces)) }

    func save(_ image: CGImage?, _ name: String) -> Bool {
        guard let image, let dest = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, "public.png" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }

    /// The whole window as the user would see it: native chrome via cacheDisplay, plus each
    /// visible terminal's last frame drawn at its place (cacheDisplay can't see GPU layers).
    func windowImage(_ window: NSWindow, surfaces: [TerminalSurfaceView]) -> CGImage? {
        guard let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: rep)
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return rep.cgImage }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        for surface in surfaces where !surface.isHidden {
            if let img = surface.snapshot() { ctx.cgContext.draw(img, in: surface.convert(surface.bounds, to: content)) }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    /// The colour the window's own views show at `point` (in `view`'s coordinates). Terminals are
    /// left out: they are not the app's colours.
    func chromePixel(at point: NSPoint, of view: NSView, in window: NSWindow) -> ThemeColor? {
        guard let content = window.contentView, let image = windowImage(window, surfaces: []) else { return nil }
        let p = content.convert(point, from: view), scale = CGFloat(image.width) / content.bounds.width
        // A picture counts its rows from the top, the content view from the bottom.
        return NSBitmapImageRep(cgImage: image).colorAt(x: Int(p.x * scale), y: Int((content.bounds.height - p.y) * scale))
            .flatMap { ThemeColor($0) }
    }

    /// In the lowest scroll view in `view` (the diff), a row that is redder at 30% of its width and
    /// greener at 80%: a removed line beside an added one. Only the side-by-side diff draws that; a
    /// unified row is one colour across, and as wide as its text, so it may end before 80%: a red
    /// row beside the bare card must not count, which is why the right side has to be greener too.
    /// One picture of the window.
    func sideBySide(_ window: NSWindow, _ view: NSView) -> Bool {
        func scrolls(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(scrolls) }
        guard let content = window.contentView, let image = windowImage(window, surfaces: []),
              let diff = scrolls(view).min(by: { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }) else { return false }
        let rep = NSBitmapImageRep(cgImage: image), scale = CGFloat(image.width) / content.bounds.width
        func pixel(_ fraction: CGFloat, _ y: CGFloat) -> (r: Int, g: Int) {
            let p = content.convert(NSPoint(x: diff.bounds.width * fraction, y: y), from: diff)
            guard let c = rep.colorAt(x: Int(p.x * scale), y: Int((content.bounds.height - p.y) * scale)).flatMap({ ThemeColor($0) }) else { return (0, 0) }
            return (Int(c.r), Int(c.g))
        }
        // The fills are faint (16% and 14%): in Frost dark the pair differs by about 28 of 255 in
        // red minus green, and the green side is about 9 greener.
        return stride(from: 0, to: diff.bounds.height, by: 2).contains { y in
            let (l, r) = (pixel(0.3, y), pixel(0.8, y))
            return (l.r - l.g) - (r.r - r.g) > 16 && r.g - l.g > 4
        }
    }

    /// Fraction of pixels that differ from the top-left pixel: > 0 means something was drawn.
    static func inkRatio(_ image: CGImage?) -> Double {
        guard let image, let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return 0 }
        let bpp = image.bitsPerPixel / 8, row = image.bytesPerRow
        var differ = 0, total = 0
        for y in stride(from: 0, to: image.height, by: 2) {
            for x in stride(from: 0, to: image.width, by: 2) {
                let o = y * row + x * bpp
                if p[o] != p[0] || p[o + 1] != p[1] || p[o + 2] != p[2] { differ += 1 }
                total += 1
            }
        }
        return total == 0 ? 0 : Double(differ) / Double(total)
    }

    static func sameImage(_ a: CGImage?, _ b: CGImage?) -> Bool {
        guard let a, let b, a.width == b.width, a.height == b.height,
              let da = a.dataProvider?.data, let db = b.dataProvider?.data else { return false }
        return CFEqual(da, db)
    }

    /// Synthetic keys still go through interpretKeyEvents, so an input method would change them.
    static var inputSourceIsKeyboardLayout: (ok: Bool, id: String) {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let t = TISGetInputSourceProperty(src, kTISPropertyInputSourceType),
              let i = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return (false, "unknown") }
        let type = Unmanaged<CFString>.fromOpaque(t).takeUnretainedValue() as String
        return (type == (kTISTypeKeyboardLayout as String), Unmanaged<CFString>.fromOpaque(i).takeUnretainedValue() as String)
    }

    fileprivate static func usKey(_ ch: Character) -> (UInt16, Bool)? {
        let plain: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
            "p": 35, "\r": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, " ": 49, "`": 50,
        ]
        let shifted: [Character: Character] = [
            ">": ".", "<": ",", "$": "4", "(": "9", ")": "0", "*": "8", "_": "-", "+": "=", "\"": "'",
            ":": ";", "|": "\\", "&": "7", "{": "[", "}": "]", "!": "1", "@": "2", "#": "3", "%": "5", "^": "6", "~": "`", "?": "/",
        ]
        if let c = plain[ch] { return (c, false) }
        if let base = shifted[ch], let c = plain[base] { return (c, true) }
        if ch.isUppercase, let c = plain[Character(ch.lowercased())] { return (c, true) }
        return nil
    }
}

// MARK: Scenarios

extension SelfTest {
    func runAll(app: AppDelegate) async {
        let window = app.window!, ws = app.workspace!
        // One pane by default, which is what a new workspace was before defaults: every ⌘N and
        // double-click below keeps its meaning, ⇧⌘N's window 2 copies it, and the fixture saves it.
        app.store.newWorkspaceLayout = .pane
        let source = Self.inputSourceIsKeyboardLayout
        check("keyboard input source is a plain layout (no IME active)", source.ok, source.id)
        check("the generated Ghostty config loads without diagnostics", app.configDiagnostics.isEmpty, app.configDiagnostics.joined(separator: "; "))
        // The run uses the login shell (the normal launch path); its checks and its rc-file
        // isolation (ZDOTDIR) are written for zsh, the macOS default.
        let shell = String(cString: getpwuid(getuid()).pointee.pw_shell)
        check("the login shell is zsh (the self-test needs it)", shell.hasSuffix("/zsh"), shell)
        guard shell.hasSuffix("/zsh") else { return }
        guard let first = ws.focusedTab else { check("first tab exists", false); return }
        // The inspector over the terminals (the default) starts closed. Every check but
        // runInspectorOver's has it beside them and open, as windows were before that setting.
        let startedClosed = app.settings.inspectorPlacement == .over && app.content.inspectorOver && !app.content.inspectorVisible
        app.settingsWindow.apply { $0.inspectorPlacement = .beside }
        app.applySettings()
        app.content.inspectorVisible = true
        await runSingleSurface(window: window, surface: first.surface)
        await runWorkspaces(app: app, a: first)
        await runChrome(app: app, a: first)
        await runSidebarGroups(app: app, a: first)
        await runLayouts(app: app, a: first)
        await runStartHere(app: app)
        await runTools(app: app)
        await runAbout(app: app)
        await runPalette(app: app, a: first)
        await runSettings(app: app, a: first)
        await runDropZones(app: app, a: first)
        await runPaneHeader(app: app, a: first)
        await runShortcuts(app: app, a: first)
        await runTerminalKeys(app: app, a: first)
        await runShortcutSettings(app: app, a: first)
        await runClaudeCode(app: app, a: first)
        await runInspector(app: app, a: first)
        await runInspectorOver(app: app, a: first, startedClosed: startedClosed)
        await runUsageIcons(app: app, a: first)
        await runCodex(app: app, a: first)
        await runRemoteStatus(app: app, a: first)
        await runTelemetry(app: app, a: first)
        await runGitPanel(app: app, a: first)
        await runNewTask(app: app)
        await runPanes(window: window, ws: ws, a: first)
    }

    /// Milestone items 1, 2, 5 on one surface: renders, takes typed input, TERM, clipboard both ways.
    func runSingleSurface(window: NSWindow, surface: TerminalSurfaceView) async {
        let d = dir.path
        let prompt = await wait(8) { surface.visibleText().contains("%") }
        check("shell prompt appears", prompt, String(surface.visibleText().prefix(120)))
        try? await Task.sleep(for: .milliseconds(300))
        let frame = surface.snapshot()
        check("terminal frame rendered (non-blank pixels)", Self.inkRatio(frame) > 0.0005,
              "ink=\(String(format: "%.4f", Self.inkRatio(frame))) size=\(frame?.width ?? 0)x\(frame?.height ?? 0) saved=\(save(frame, "surface-1.png"))")

        let typed = await runInShell("echo TERMSPACE_OK_$((6*7)) > '\(d)/typed.txt'", expecting: "typed.txt", in: window)
        check("typed command runs in the shell", typed == "TERMSPACE_OK_42", typed ?? "no file")

        let term = await runInShell("echo $TERM $TERM_PROGRAM > '\(d)/term.txt'", expecting: "term.txt", in: window)
        check("TERM is xterm-ghostty", term?.hasPrefix("xterm-ghostty") == true, term ?? "no file")

        // Shell integration is what lets an idle tab close without a question; a per-terminal
        // variable must arrive without switching it off.
        let env = await runInShell("echo \"integration=${+functions[_ghostty_precmd]} tab=$TERMSPACE_SELFTEST_TAB\" > '\(d)/shellenv.txt'", expecting: "shellenv.txt", in: window)
        check("the shell has Ghostty shell integration and the per-terminal variable", env == "integration=1 tab=1", env ?? "no file")

        // A plain ssh typed at the prompt goes through Termspace's function (README "A plain ssh
        // typed in a tab"). Nothing is typed unless `ssh` on the shell's PATH is the stand-in
        // (`installSSHStub`), so a test never reaches the real ssh; the hosts are *.invalid too.
        let whichSSH = await runInShell("whence -p ssh > '\(d)/which-ssh.txt'", expecting: "which-ssh.txt", in: window)
        func plainSSH(_ line: String) async -> String? {
            guard whichSSH == dir.appendingPathComponent("no-real-ai/ssh").path else { return "ssh on PATH is \(whichSSH ?? "unknown"), not the stand-in: nothing typed" }
            return await runInShell(line, expecting: "plain-ssh.txt", in: window)
        }
        let plain = await plainSSH("ssh -t plain.invalid 'tmux new -A -s main'")
        check("a plain ssh typed in a tab gets a TERM every server knows, and nothing else is changed",
              plain == "3 -t plain.invalid tmux new -A -s main TERM=xterm-256color LC_TERMSPACE=", plain ?? "no file")
        let own = await plainSSH("TERM=vt100 ssh own.invalid")
        check("a TERM the user gives ssh is sent as given", own == "1 own.invalid TERM=vt100 LC_TERMSPACE=", own ?? "no file")
        let kept = await plainSSH("command ssh keep.invalid"), script = await plainSSH("sh -c 'ssh script.invalid'")
        check("command ssh, and ssh run by a script, keep the tab's own TERM",
              kept == "1 keep.invalid TERM=xterm-ghostty LC_TERMSPACE=" && script == "1 script.invalid TERM=xterm-ghostty LC_TERMSPACE=", "\(kept ?? "no file") | \(script ?? "no file")")
        // The app's copies of Ghostty's zsh and bash scripts each hold the build's one hook line
        // (scripts/hook-shell-integration.sh; an incremental build keeps an earlier build's lines,
        // so a broken build step shows on a clean build, as scripts/package.sh makes one), and the
        // function in the app runs right in both shells.
        let resources = Bundle.main.resourceURL!, function = resources.appendingPathComponent("shell/termspace-ssh.sh")
        let hooks = ["zsh/ghostty-integration", "bash/ghostty.bash"].map { file in
            let text = try? String(contentsOf: resources.appendingPathComponent("ghostty/shell-integration/\(file)"), encoding: .utf8)
            return "\(file) \(text.map { $0.split(separator: "\n").filter { $0.contains("shell/termspace-ssh.sh") }.count } ?? -1)"
        }
        let scratch = dir
        let functionFails = await Task.detached { SSH.functionCheck(script: function, in: scratch) }.value
        check("the app carries the ssh function: one hook line in Ghostty's zsh and bash scripts, and in zsh and bash a user's own function, alias and TERM are kept",
              hooks == ["zsh/ghostty-integration 1", "bash/ghostty.bash 1"] && FileManager.default.fileExists(atPath: function.path) && functionFails.isEmpty,
              "hook lines \(hooks), function file \(FileManager.default.fileExists(atPath: function.path)), function \(functionFails)")

        // ⌘← is one of the "natural text editing" binds our config restores after `keybind = clear`:
        // it must jump to the start of the line, so "echo " lands in front of what was typed.
        type("BIND_OK > '\(d)/bind.txt'", in: window)
        arrow(0x7B, NSLeftArrowFunctionKey, [.command], in: window)
        let bound = await runInShell("echo ", expecting: "bind.txt", in: window)
        check("⌘← moves to the start of the line (restored keybind)", bound == "BIND_OK", bound ?? "no file")

        // Clipboard: paste in, then copy out. Every item and type on the clipboard is restored.
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        defer { pb.clearContents(); pb.writeObjects(saved) }
        pb.clearContents()
        pb.setString("PASTE_OK_7", forType: .string)
        type("echo ", in: window)
        await edit("v", #selector(NSText.paste(_:)), surface, in: window)
        let pasted = await runInShell(" > '\(d)/paste.txt'", expecting: "paste.txt", in: window)
        check("Cmd+V pastes into the shell", pasted == "PASTE_OK_7", pasted ?? "no file")
        // A file copied in Finder is on the clipboard as a file, not as text.
        let copiedFile = dir.appendingPathComponent("copied file (1).txt")
        pb.clearContents()
        pb.writeObjects([copiedFile as NSURL])
        type("echo ", in: window)
        await edit("v", #selector(NSText.paste(_:)), surface, in: window)
        let pastedPath = await runInShell(" > '\(d)/paste-file.txt'", expecting: "paste-file.txt", in: window)
        // A name with line breaks in it: typed as it is, its middle line would run as a command
        // of its own. It arrives as one word, and `echo` gives the name back whole.
        let hostileFile = dir.appendingPathComponent("a\necho INJECTED\nb.txt")
        pb.clearContents()
        pb.writeObjects([hostileFile as NSURL])
        type("echo -E ", in: window)
        await edit("v", #selector(NSText.paste(_:)), surface, in: window)
        _ = await runInShell(" > '\(d)/paste-file-2.txt'", expecting: "paste-file-2.txt", in: window)
        let hostilePasted = (try? String(contentsOf: dir.appendingPathComponent("paste-file-2.txt"), encoding: .utf8)) ?? "no file"
        let words = ["/a/b c (1).txt": #"/a/b\ c\ \(1\).txt"#, "/a/it's": #"/a/it\'s"#, "/a/b~c^d": #"/a/b\~c\^d"#, "/a/x\ny": #"$'/a/x\x0ay'"#,
                     // A special character with a combining accent on it is still that character to a shell.
                     "/a/x'\u{301}y>\u{301}z;\u{301}": "/a/x\\'\u{301}y\\>\u{301}z\\;\u{301}", "/a/file@2x+1,b:c%d.png": "/a/file@2x+1,b:c%d.png", "/a/a==ls": "/a/a\\=\\=ls",
                     // U+0600 joins the character after it into one: the semicolon must still get its backslash.
                     "/a/a\u{600};pwd": "/a/a\u{600}\\;pwd",
                     "/a/$(id)`id`!1|&<>*?[]{}#\"\\": ##"/a/\$\(id\)\`id\`\!1\|\&\<\>\*\?\[\]\{\}\#\"\\"##,
                     "/a/q'\u{1b}[201~\\": #"$'/a/q\x27\x1b\x5b201\x7e\x5c'"#, "/a/\u{85}z": #"$'/a/\xc2\x85z'"#,
                     "/a/it's!x $HOME\n": #"$'/a/it\x27s\x21x\x20\x24HOME\x0a'"#, "/a/日本 語\t": #"$'/a/日本\x20語\x09'"#]
        let wrongWords = words.filter { TerminalSurfaceView.shellPath($0.key) != $0.value }.map { "\($0.key.debugDescription) → \(TerminalSurfaceView.shellPath($0.key))" }
        check("Cmd+V of a file copied in Finder pastes its path, escaped for the shell",
              pastedPath == copiedFile.path && hostilePasted == hostileFile.path + "\n" && wrongWords.isEmpty,
              "\(pastedPath ?? "no file") | \(hostilePasted.debugDescription) | \(wrongWords)")

        pb.clearContents()
        await edit("a", #selector(NSText.selectAll(_:)), surface, in: window)
        await edit("c", #selector(NSText.copy(_:)), surface, in: window)
        let copied = await wait(3) { pb.string(forType: .string)?.contains("echo TERMSPACE_OK_$((6*7))") == true }
        check("Cmd+A, Cmd+C copies terminal text", copied, String((pb.string(forType: .string) ?? "nil").prefix(80)))
        try? surface.visibleText().write(to: dir.appendingPathComponent("viewport-end.txt"), atomically: true, encoding: .utf8)
        _ = save(surface.snapshot(), "surface-end.png")
        note("window", "frontmost=\(NSApp.isActive) occlusionVisible=\(window.occlusionState.contains(.visible)) key=\(window.isKeyWindow) screen=\(window.screen?.localizedName ?? "nil")")
        type("clear\r", in: window)
    }

    /// An Edit-menu shortcut. Those items target the first responder, which AppKit resolves only in
    /// the key window. When we are not frontmost (the user is in another app) the same action is
    /// sent straight to the terminal instead, and the report says so.
    func edit(_ key: Character, _ action: Selector, _ surface: TerminalSurfaceView, in window: NSWindow) async {
        if window.isKeyWindow && NSApp.isActive {
            command(key, in: window)
        } else {
            note("editShortcuts", "sent as actions, not Cmd keys (app not frontmost)")
            // Keep the order: typed keys already in the queue reach the shell first, and the
            // action has landed before anything typed after it.
            try? await Task.sleep(for: .milliseconds(300))
            NSApp.sendAction(action, to: surface, from: nil)
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// True when no normal window of another app is behind ours in the system's front-to-back list
    /// (window-list metadata only; needs no Screen Recording permission).
    static func isBehindAllNormalWindows(_ window: NSWindow) -> Bool {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        guard let mine = list.firstIndex(where: { ($0[kCGWindowNumber as String] as? Int) == window.windowNumber }) else { return true }
        let me = Int(getpid())
        return !list[(mine + 1)...].contains { ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowOwnerPID as String] as? Int) != me }
    }

    static func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
    }

    /// The menu item of a command in the shortcut table (the one on show, not the hidden twin of Bigger Text).
    static func menuItem(_ id: String) -> NSMenuItem? {
        NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.identifier?.rawValue == id && !$0.isHidden }
    }

    static func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    /// A real left click (down + up through the event queue) in the middle of `view`.
    func click(_ view: NSView?, in window: NSWindow) {
        guard let view else { check("test found the view to click", false); return }
        click(at: NSPoint(x: view.bounds.midX, y: view.bounds.midY), of: view, in: window)
    }

    /// The same click at `point`, in `view`'s coordinates. `count` 2 = a double-click; `from` 2 with
    /// it = only a double-click's second click.
    func click(at point: NSPoint, of view: NSView, in window: NSWindow, count: Int = 1, from first: Int = 1) {
        let p = view.convert(point, to: nil)
        for n in first...count {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let ev = NSEvent.mouseEvent(with: kind, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n,
                                               pressure: kind == .leftMouseDown ? 1 : 0) {
                    NSApp.postEvent(ev, atStart: false)
                }
            }
        }
    }

    /// A real mouse drag: down at `point` (window coordinates), dragged by each of `dxs` in turn, up at the last.
    /// Without `press` or `release` it is the rest, or the start, of a drag (for something to happen in between).
    func drag(from point: NSPoint, by dxs: [Double], in window: NSWindow, press: Bool = true, release: Bool = true) {
        let steps = (press ? [(NSEvent.EventType.leftMouseDown, 0.0)] : []) + dxs.map { (NSEvent.EventType.leftMouseDragged, $0) }
            + (release ? [(.leftMouseUp, dxs.last ?? 0)] : [])
        for (kind, dx) in steps {
            if let ev = NSEvent.mouseEvent(with: kind, location: NSPoint(x: point.x + dx, y: point.y), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1) {
                NSApp.postEvent(ev, atStart: false)
            }
        }
    }

    /// Brings a window forward as the one commands act on. A key posted to a window reaches it by
    /// the event's window while the app is not active (a default run), but by the key window in a
    /// --front run, so every key goes out after this, for the window it is for.
    func bringToFront(_ w: TerminalWindow, app: AppDelegate) async {
        app.bringForward(w)
        _ = await wait(1) { !NSApp.isActive || w.window.isKeyWindow }
    }

    /// Confirms the "process still running" sheet the way the user can right now.
    private func confirmSheet(in window: NSWindow) {
        // While a sheet is up it is the key window, not its parent.
        if NSApp.isActive, let sheet = window.attachedSheet, sheet.isKeyWindow {
            post(36, chars: "\r", in: sheet) // Return = "Close"
        } else if let sheet = window.attachedSheet {
            // Not frontmost (the user is in another app): a sheet only takes keys in the key window.
            note("sheetConfirm", "clicked Close directly (window not key)")
            Self.buttons(in: sheet.contentView).first { $0.title == "Close" }?.performClick(nil)
        }
    }

    private func arrow(_ code: UInt16, _ scalar: Int, _ flags: NSEvent.ModifierFlags, in window: NSWindow) {
        post(code, chars: String(UnicodeScalar(scalar)!), flags: flags.union([.numericPad, .function]), in: window)
    }

    private func prompt(_ tab: Tab) async -> Bool {
        await wait(8) { tab.surface.visibleText().contains("%") }
    }

    private func tabItem(_ tab: Tab, _ ws: WorkspaceController) -> TabItemView? {
        ws.group(of: tab).flatMap { ws.view(for: $0) }.flatMap { Self.views(TabItemView.self, in: $0).first { $0.tab === tab } }
    }

    /// Workspaces and the sidebar. Switching keeps every shell alive; a hidden workspace neither
    /// renders nor takes the keyboard; a workspace's last tab closing never quits while another
    /// workspace is open. Ends as it began: one workspace, the keyboard in `a`.
    func runWorkspaces(app: AppDelegate, a: Tab) async {
        let window = app.window!, store = app.store!, content = app.content!, d = dir.path
        let ws1 = store.current
        let pidA = await shellPID("ws1", in: window)
        let frameBefore = a.surface.snapshot()
        let state = { "workspaces=\(store.all.count) current=\(store.current.name) keyboardInA=\(window.firstResponder === a.surface)" }

        command("n", in: window)
        guard await wait(3, { store.all.count == 2 && store.current !== ws1 }), let b = store.current.focusedTab else {
            check("Cmd+N opens a second workspace, shows it and gives it the keyboard", false, state()); return
        }
        let ws2 = store.current
        check("Cmd+N opens a second workspace, shows it and gives it the keyboard",
              window.firstResponder === b.surface && !ws2.rootView.isHidden && ws1.rootView.isHidden, state())
        check("the hidden workspace's terminal stops rendering and stays in the window",
              !a.surface.visible && b.surface.visible && a.surface.windowDetachCount == 0,
              "A visible=\(a.surface.visible) detaches=\(a.surface.windowDetachCount) B visible=\(b.surface.visible)")
        _ = await prompt(b)
        let pidB = await shellPID("ws2", in: window)
        check("typing goes to the new workspace's shell", pidA != nil && pidB != nil && pidB != pidA, "A=\(pidA ?? "-") B=\(pidB ?? "-")")

        // A second tab there, so the workspace has a focus to remember and a tab to lose later.
        command("t", in: window)
        _ = await wait(3) { ws2.groups[0].tabs.count == 2 }
        guard let b2 = ws2.focusedTab, b2 !== b else { check("Cmd+T opens a tab in the second workspace", false, state()); return }
        _ = await prompt(b2)
        let pidB2 = await shellPID("ws2-tab2", in: window)
        note("workspacesPicture", save(windowImage(window, surfaces: [b2.surface]), "window-workspaces.png") ? "window-workspaces.png" : "failed")

        // Back with the mouse, on the first row of the sidebar.
        let host = app.sidebar!, rowY = host.rootView.place(of: ws1.id)?.center ?? 0
        click(at: NSPoint(x: host.bounds.midX, y: host.isFlipped ? rowY : host.bounds.height - rowY), of: host, in: window)
        let back = await wait(3) { store.current === ws1 && window.firstResponder === a.surface }
        check("clicking a workspace in the sidebar switches to it and gives it the keyboard",
              back && ws2.rootView.isHidden && a.surface.visible && !b2.surface.visible, state())
        let pidA2 = await runInShell("echo $$ > '\(d)/pid-ws1-again.txt'", expecting: "pid-ws1-again.txt", in: window)
        check("the workspace kept its shell while hidden (same PID)", pidA != nil && pidA2 == pidA, "before=\(pidA ?? "-") after=\(pidA2 ?? "-")")
        let redrawn = await wait(3) {
            let f = a.surface.snapshot()
            return !Self.sameImage(f, frameBefore) && Self.inkRatio(f) > 0.0005
        }
        check("a workspace shown again renders new frames", redrawn)

        // Cmd+2: each workspace remembers which of its tabs had the keyboard.
        command("2", in: window)
        let remembered = await wait(3) { store.current === ws2 && window.firstResponder === b2.surface }
        let pidB2Again = await runInShell("echo $$ > '\(d)/pid-ws2-again.txt'", expecting: "pid-ws2-again.txt", in: window)
        check("Cmd+2 switches to the second workspace, to the tab that had the keyboard there",
              remembered && pidB2 != nil && pidB2Again == pidB2 && !a.surface.visible, "\(state()) tab2=\(pidB2 ?? "-") typedInto=\(pidB2Again ?? "-")")
        command("1", in: window)
        _ = await wait(3) { store.current === ws1 && window.firstResponder === a.surface }

        // Shells end in the hidden workspace (as when an agent finishes there). First one of two
        // tabs: the tab closes and the keyboard stays put. Then the last: the workspace leaves
        // the list and nothing quits.
        if let pid = pidB2.flatMap({ pid_t($0) }) { kill(pid, SIGHUP) }
        let tabGone = await wait(4) { ws2.groups.flatMap(\.tabs).count == 1 }
        try? await Task.sleep(for: .milliseconds(200))
        check("a tab closing in a hidden workspace leaves the keyboard alone",
              tabGone && store.current === ws1 && window.firstResponder === a.surface && ws2.rootView.isHidden && !b.surface.visible,
              "\(state()) tabsThere=\(ws2.groups.flatMap(\.tabs).count) B visible=\(b.surface.visible)")
        if let pid = pidB.flatMap({ pid_t($0) }) { kill(pid, SIGHUP) }
        let wsGone = await wait(4) { store.all.count == 1 }
        try? await Task.sleep(for: .milliseconds(200))
        check("a hidden workspace whose last shell exits leaves the list; the app stays open",
              wsGone && store.current === ws1 && window.firstResponder === a.surface, state())
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }

        // The same in the workspace on screen: its neighbour takes over.
        command("n", in: window)
        if await wait(3, { store.all.count == 2 && store.current !== ws1 }), let c = store.current.focusedTab {
            _ = await prompt(c)
            _ = await shellPID("ws3", in: window)
            type("exit\r", in: window)
            let landed = await wait(4) { store.all.count == 1 && store.current === ws1 && window.firstResponder === a.surface }
            check("`exit` in a workspace's last tab closes that workspace and shows its neighbour",
                  landed && !ws1.rootView.isHidden && a.surface.visible && window.attachedSheet == nil, state())
            let pidA3 = await runInShell("echo $$ > '\(d)/pid-ws1-third.txt'", expecting: "pid-ws1-third.txt", in: window)
            check("typing goes to the neighbour afterwards", pidA != nil && pidA3 == pidA, "typedInto=\(pidA3 ?? "-")")
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        } else {
            check("`exit` in a workspace's last tab closes that workspace and shows its neighbour", false, state())
            check("typing goes to the neighbour afterwards", false, state())
        }

        // A closed workspace must really go away (its views used to keep it alive for good).
        weak var closedWorkspace: WorkspaceController?
        var openedTemporary = false
        if let temporary = store.add() {
            closedWorkspace = temporary
            openedTemporary = true
            if let tab = temporary.focusedTab { _ = await prompt(tab); _ = await shellPID("temporary", in: window) }
            store.close(temporary, force: true)
        }
        let released = await wait(4) { closedWorkspace == nil && TerminalSurfaceView.pendingFrees == 0 }
        check("a closed workspace is released, and the keyboard is back in the first one",
              openedTemporary && released && store.all.count == 1 && window.firstResponder === a.surface,
              "opened=\(openedTemporary) released=\(closedWorkspace == nil) \(state())")

        // Open Folder: the panel can't be driven from here, so this starts where the panel ends.
        let folder = dir.appendingPathComponent("project folder")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let ws4 = store.add(directory: folder.path), let t = ws4.focusedTab {
            _ = await prompt(t)
            _ = await shellPID("folder", in: window)
            let cwd = await runInShell("pwd -P > '\(d)/cwd.txt'", expecting: "cwd.txt", in: window)
            let real = realpath(folder.path, nil).map { p in defer { free(p) }; return String(cString: p) }
            check("a workspace opened on a folder is named after it and starts its shell there",
                  ws4.name == "project folder" && cwd != nil && cwd == real, "name=\(ws4.name) cwd=\(cwd ?? "-")")
            await saveArrangement(app: app, ws: ws4, first: t, folder: folder)
            post(13, chars: "W", flags: [.command, .shift], in: window) // Cmd+Shift+W
            let closed = await wait(4) { store.all.count == 1 && store.current === ws1 && window.firstResponder === a.surface }
            check("Cmd+Shift+W closes an idle workspace without asking", closed && window.attachedSheet == nil,
                  "\(state()) sheet=\(window.attachedSheet != nil) tabsLeft=\(ws4.groups.map(\.tabs.count)) busy=\(ws4.groups.flatMap(\.tabs).filter(\.surface.needsConfirmClose).count)")
            if window.attachedSheet != nil { confirmSheet(in: window) }
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        } else {
            check("a workspace opened on a folder is named after it and starts its shell there", false, state())
            check("Cmd+Shift+W closes an idle workspace without asking", false, state())
        }

        check("a saved selection keeps pointing at its entry when another could not be restored",
              restoredItem([nil, "b", "c"], at: 1) == "b" && restoredItem([nil, "b"], at: 0) == nil
                && restoredItem(["a"], at: 5) == nil && restoredItem([String?](), at: 0) == nil)

        // A layout file this version can't read is set aside, never overwritten by the next save.
        let bad = dir.appendingPathComponent("bad-layout.json")
        try? "{ not a layout".write(to: bad, atomically: true, encoding: .utf8)
        let ignored = LayoutFile.load(bad) == nil
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        check("an unreadable layout file is ignored and kept aside", ignored && !exists(bad) && exists(bad.appendingPathExtension("unreadable")))
        // The same for a good file that can't be opened (no permission): it is not a first launch.
        let locked = dir.appendingPathComponent("locked-layout.json")
        LayoutFile.save(SavedLayout(workspaces: store.saved.workspaces), to: locked)
        try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        let lockedIgnored = LayoutFile.load(locked) == nil
        // And for one far too big to be a layout (a good one, padded: only its size is wrong).
        let huge = dir.appendingPathComponent("huge-layout.json")
        LayoutFile.save(SavedLayout(workspaces: store.saved.workspaces), to: huge)
        if let handle = FileHandle(forWritingAtPath: huge.path) { handle.seekToEndOfFile(); handle.write(Data(repeating: 0x20, count: largestOwnFile)); handle.closeFile() }
        let hugeIgnored = LayoutFile.load(huge) == nil && !exists(huge) && exists(huge.appendingPathExtension("unreadable"))
        check("a layout file that can't be opened is kept aside too",
              lockedIgnored && !exists(locked) && exists(locked.appendingPathExtension("unreadable")) && hugeIgnored, "locked=\(lockedIgnored) huge=\(hugeIgnored)")
        // A restore that lost terminals keeps the file as it was read, before any save replaces it.
        let full = dir.appendingPathComponent("full-layout.json")
        let two = SavedLayout(workspaces: [SavedWorkspace(name: "w", root: .split(vertical: true, ratio: 0.5,
            first: .group(tabs: [SavedTab(), SavedTab()], selected: 0), second: .group(tabs: [SavedTab()], selected: 0)))])
        let one = SavedLayout(workspaces: [SavedWorkspace(name: "w", root: .group(tabs: [SavedTab(), SavedTab()], selected: 0))])
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        LayoutFile.save(two, to: full)
        let noneWhenWhole = LayoutFile.keepCopyIfPartlyRestored(two, restoredTabs: 3, file: full, now: t0) == nil
        let first = LayoutFile.keepCopyIfPartlyRestored(two, restoredTabs: 2, file: full, now: t0)
        // The next launch reads the reduced file and loses one more: both copies exist, each as read.
        LayoutFile.save(one, to: full)
        let second = LayoutFile.keepCopyIfPartlyRestored(one, restoredTabs: 1, file: full, now: t0.addingTimeInterval(60))
        let bothKept = first != nil && second != nil && first != second
            && first.flatMap(LayoutFile.load) == two && second.flatMap(LayoutFile.load) == one
        for i in 2...6 { LayoutFile.keepCopyIfPartlyRestored(one, restoredTabs: 1, file: full, now: t0.addingTimeInterval(Double(i) * 60)) }
        let copies = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("full-layout.json.before-partial-restore-") }
        check("each restore that lost terminals keeps its own copy of the file as read, and the five newest stay",
              two.tabCount == 3 && noneWhenWhole && bothKept && copies.count == 5 && !(first.map(exists) ?? true),
              "noneWhenWhole=\(noneWhenWhole) bothKept=\(bothKept) copies=\(copies.count)")
        var restartSafe = LayoutFile.selfCheck(in: dir)
        // Every launch and save notice fits its toast, with an earlier day's date (the longest, also
        // across New Year) and one over ten months old: at wide times, in 12- and 24-hour locales
        // and the Mac's own.
        let calendar = Calendar.current
        let moments = [(2026, 9, 28, 20, 8), (2026, 1, 12, 0, 8), (2026, 11, 28, 10, 58), (2026, 12, 30, 23, 58), (2027, 1, 2, 12, 8)]
            .compactMap { calendar.date(from: DateComponents(year: $0.0, month: $0.1, day: $0.2, hour: $0.3, minute: $0.4)) }
        for locale in [Locale.current] + ["en_US", "en_GB", "en_AU", "ja_JP", "mn_MN", "de_DE"].map(Locale.init(identifier:)) {
            for now in moments {
                for earlier in [now.addingTimeInterval(-3 * 86_400), now.addingTimeInterval(-400 * 86_400)] {
                    let notices = [(LaunchMarker.LastRun.unclean, LaunchNotice.Layout.restored(savedAt: earlier), 3, 3), (.unclean, .restored(savedAt: earlier), 12, 345),
                                   (.unclean, .restored(savedAt: earlier), 0, 3), (.unclean, .unreadable, 0, 0), (.clean, .unreadable, 0, 0), (.unclean, .none, 0, 0),
                                   (.unsaved, .restored(savedAt: earlier), 3, 3)]
                        .compactMap { LaunchNotice.text(lastRun: $0.0, layout: $0.1, restored: $0.2, of: $0.3, now: now, locale: locale) }
                        + [LaunchNotice.saveFailed(POSIXError(.ENOSPC), savedAt: earlier, now: now, locale: locale), LaunchNotice.saveFailed(POSIXError(.EACCES), savedAt: nil, now: now, locale: locale),
                           LaunchNotice.saveFailed(CocoaError(.coderInvalidValue), savedAt: earlier, now: now, locale: locale)]
                    for notice in notices where !ToastView.fits(title: notice.title, body: notice.body, lines: 3) {
                        restartSafe.append("does not fit its toast (\(locale.identifier)): \(notice.title) / \(notice.body)")
                    }
                }
            }
        }
        if let plugin = ClaudeCodeIntegration.updateNotice(from: "1.0.0", to: "10.10.10", registered: true), !ToastView.fits(title: plugin.title, body: plugin.body, lines: 3) {
            restartSafe.append("does not fit its toast: \(plugin.title) / \(plugin.body)")
        }
        check("restart-safe saving, the launch marker and the quit-reason rule hold their own checks, and every notice fits its toast", restartSafe.isEmpty, restartSafe.joined(separator: "; "))
        let windowRules = SavedLayout.selfCheck() + PaneLayout.selfCheck() + WindowRouting.selfCheck()
        check("windows: the saved form and the routing rule hold their own checks", windowRules.isEmpty, windowRules.joined(separator: "; "))
        // This launch's marker. The runner gives a copy to the second launch: the one a killed launch leaves behind.
        let marker = LaunchMarker.url(in: app.supportFolder), fixture = dir.appendingPathComponent("running-fixture")
        let held = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: fixture)
        let copied = (try? FileManager.default.copyItem(at: marker, to: fixture)) != nil
        check("the launch marker is there while the app runs", held.hasPrefix("\(getpid()) ") && copied,
              "marker=\(held.trimmingCharacters(in: .whitespacesAndNewlines)) copied=\(copied)")

        // The sidebar: hide and show, move to the right, resize with the mouse, and back.
        let panes = store.container
        let width0 = panes.frame.width, x0 = panes.frame.minX
        command("b", in: window)
        let hidden = await wait(3) { !content.sidebarVisible }
        window.layoutIfNeeded()
        let widthHidden = panes.frame.width
        command("b", in: window)
        let shown = await wait(3) { content.sidebarVisible }
        window.layoutIfNeeded()
        check("Cmd+B hides the sidebar, gives its width to the terminals, and shows it again",
              hidden && shown && widthHidden >= width0 + 100 && panes.frame.width == width0 && !host.isHidden,
              "terminal area \(Int(width0))→\(Int(widthHidden))→\(Int(panes.frame.width)) pt")
        app.moveSidebar(nil)
        window.layoutIfNeeded()
        // The inspector takes the side the sidebar left; without it the terminals start further left.
        let inspectorLeft = !content.inspectorVisible ? panes.frame.minX < x0 : app.inspector.frame.minX == 0 && app.inspector.frame.maxX <= panes.frame.minX
        check("the sidebar moves to the right of the terminals, the inspector to their left", inspectorLeft && host.frame.minX >= panes.frame.maxX,
              "terminals x=\(Int(panes.frame.minX)) sidebar x=\(Int(host.frame.minX)) inspector x=\(Int(app.inspector.frame.minX))")
        let sidebar0 = content.sidebarWidth, handle = content.sidebarHandle
        let grab = content.convert(NSPoint(x: handle.midX, y: handle.midY), to: nil)
        for (kind, dx) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, -30.0), (.leftMouseDragged, -60.0), (.leftMouseUp, -60.0)] {
            if let ev = NSEvent.mouseEvent(with: kind, location: NSPoint(x: grab.x + dx, y: grab.y), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1) {
                NSApp.postEvent(ev, atStart: false)
            }
        }
        let resized = await wait(3) { abs(content.sidebarWidth - sidebar0 - 60) < 2 }
        window.layoutIfNeeded()
        let drawnResized = abs(host.frame.width - content.sidebarWidth) < 1
        // Hidden, or moved to the other side, in the middle of a drag of its edge: the drag ends there,
        // so the rest of it neither sizes a sidebar nobody sees nor measures from the other side.
        var midDrag: [String] = []
        for (name, change) in [("hidden", { app.toggleSidebar(nil) }), ("moved", { app.moveSidebar(nil) })] as [(String, () -> Void)] {
            window.layoutIfNeeded()
            let start = content.sidebarWidth, at = content.convert(NSPoint(x: content.sidebarHandle.midX, y: content.sidebarHandle.midY), to: nil)
            drag(from: at, by: [-20], in: window, release: false)
            let began = await wait(3) { abs(content.sidebarWidth - start - 20) < 2 }
            let reached = content.sidebarWidth
            change()
            drag(from: at, by: [-90, -90], in: window, press: false)
            try? await Task.sleep(for: .milliseconds(300)) // the rest of the drag is handled (nothing is to change)
            midDrag.append("\(name):\(began && content.sidebarWidth == reached ? "stopped" : "\(Int(start))→\(Int(reached))→\(Int(content.sidebarWidth))")")
            change() // back as it was
        }
        window.layoutIfNeeded()
        check("dragging the sidebar's edge resizes it, and hiding or moving it ends the drag", resized && drawnResized && midDrag == ["hidden:stopped", "moved:stopped"],
              "width \(Int(sidebar0))→\(Int(content.sidebarWidth)) pt, drawn \(Int(host.frame.width)) pt, mid-drag \(midDrag)")
        // A width outside the allowed range is brought back into it, and the layout follows.
        content.sidebarWidth = 5000
        window.layoutIfNeeded()
        let widest = WindowContentView.sidebarWidths.upperBound
        check("the sidebar never grows past its widest size", content.sidebarWidth == widest && abs(host.frame.width - widest) < 1,
              "asked 5000, got \(Int(content.sidebarWidth)) pt, drawn \(Int(host.frame.width)) pt")
        app.moveSidebar(nil)
        content.sidebarWidth = sidebar0
        window.layoutIfNeeded()
        check("through all of it the first terminal never left the window and has the keyboard again",
              a.surface.windowDetachCount == 0 && panes.frame.minX == x0 && panes.frame.width == width0 && window.firstResponder === a.surface,
              "detaches=\(a.surface.windowDetachCount) \(state())")
        type("clear\r", in: window)
    }

    /// The title bar, the sidebar's branch line, and attention marks with their toasts.
    /// Starts and ends with one workspace, one tab (`a`) and the keyboard in it.
    func runChrome(app: AppDelegate, a: Tab) async {
        let window = app.window!, store = app.store!, content = app.content!, bar = content.titleBar
        let ws1 = store.current
        let state = { "workspaces=\(store.all.count) keyboardInA=\(window.firstResponder === a.surface)" }

        // Title bar. Its buttons sit under the system's title strip, so a posted click is the proof
        // that clicks reach them there. None of them may take the keyboard.
        click(bar.sidebarButton, in: window)
        let hid = await wait(3) { !content.sidebarVisible }
        let tip = bar.sidebarButton.toolTip ?? ""
        click(bar.sidebarButton, in: window)
        let showed = await wait(3) { content.sidebarVisible }
        check("the title bar's sidebar button hides and shows the sidebar and keeps the keyboard in the terminal",
              hid && showed && tip.hasPrefix("Show Sidebar") && window.firstResponder === a.surface, "hid=\(hid) showed=\(showed) tip=\(tip)")
        click(bar.newTabButton, in: window)
        let opened = await wait(3) { ws1.groups[0].tabs.count == 2 && ws1.focusedTab !== a }
        let extra = ws1.focusedTab
        check("the title bar's new tab button opens a tab and gives it the keyboard",
              opened && extra != nil && window.firstResponder === extra?.surface, "tabs=\(ws1.groups[0].tabs.count)")
        if let extra, extra !== a { _ = await prompt(extra); _ = await shellPID("bar-tab", in: window) }

        // A double-click on a workspace's row puts a name field over it, like on a tab; Return
        // keeps the name and gives the keyboard back to the terminal. Esc drops what was typed.
        let sidebarHost = app.sidebar!
        let rowY = sidebarHost.rootView.place(of: ws1.id)?.center ?? 0
        let rowPoint = NSPoint(x: sidebarHost.bounds.midX, y: sidebarHost.isFlipped ? rowY : sidebarHost.bounds.height - rowY)
        let countBeforeRename = store.all.count // a double-click on a row opens no workspace
        click(at: rowPoint, of: sidebarHost, in: window, count: 2)
        let editing = await wait(3) { sidebarHost.renaming == ws1.id && !sidebarHost.nameField.isHidden }
        type("Main\r", in: window)
        let renamedRow = await wait(3) { ws1.name == "Main" && window.firstResponder === ws1.focusedTab?.surface }
        // The pane's header names its workspace too.
        let chipRenamed = ws1.groups.first.flatMap { ws1.view(for: $0) }.flatMap { Self.views(TabStripView.self, in: $0).first }?.chipText.hasPrefix("Main • ") == true
        click(at: rowPoint, of: sidebarHost, in: window, count: 2)
        let editingAgain = await wait(3) { sidebarHost.renaming == ws1.id && !sidebarHost.nameField.isHidden }
        type("Dropped", in: window)
        post(53, chars: "\u{1b}", in: window) // Esc
        let cancelled = await wait(3) { sidebarHost.renaming == nil && window.firstResponder === ws1.focusedTab?.surface }
        check("double-clicking a workspace in the sidebar renames it; Return keeps the name, Esc drops it, both give the keyboard back",
              editing && renamedRow && chipRenamed && editingAgain && cancelled && ws1.name == "Main" && app.sidebar.rootView.items.first?.name == "Main" && bar.switcherButton.text == "Main"
                && store.all.count == countBeforeRename,
              "editing=\(editing) name=\(ws1.name) chip=\(chipRenamed) cancelled=\(cancelled) workspaces=\(countBeforeRename)→\(store.all.count)")
        store.rename(ws1, to: "Workspace 1") // the checks after this one go by that name

        // A double-click on the empty space below the rows opens a workspace, as the "+" does. A
        // double-click on the header's title, the footer's count, the strip beside a row or the gap
        // under the last row (a double-click that just misses a row) opens none and renames nothing.
        // No single click: a lone posted click never reaches the filler's gesture (with `count: 1`
        // it opened nothing), so it would prove nothing. `once` catches a gesture that fires on
        // each click.
        let countBefore = store.all.count, height = sidebarHost.bounds.height
        let fromTop = { (x: CGFloat, y: CGFloat) in NSPoint(x: x, y: sidebarHost.isFlipped ? y : height - y) }
        let empty = sidebarHost.rootView.emptyCenter(height: height)
        let lastY = sidebarHost.rootView.items.last.flatMap { sidebarHost.rootView.place(of: $0.id)?.center } ?? 0
        let gapY = lastY + (SidebarView.rowHeight + SidebarView.rowSpacing) / 2
        click(at: fromTop(60, 17), of: sidebarHost, in: window, count: 2)
        click(at: fromTop(60, height - 17), of: sidebarHost, in: window, count: 2)
        click(at: fromTop(4, rowY), of: sidebarHost, in: window, count: 2)
        try? await Task.sleep(for: .milliseconds(400))
        let edgesNone = store.all.count == countBefore
        click(at: fromTop(sidebarHost.bounds.midX, gapY), of: sidebarHost, in: window, count: 2)
        try? await Task.sleep(for: .milliseconds(400))
        let gapNone = store.all.count == countBefore && sidebarHost.renaming == nil
        if let empty { click(at: fromTop(sidebarHost.bounds.midX, empty), of: sidebarHost, in: window, count: 2) }
        let emptyAdded = await wait(3) { store.all.count > countBefore }
        try? await Task.sleep(for: .milliseconds(600))
        let once = store.all.count == countBefore + 1, fresh = store.all.last
        let shown = fresh !== ws1 && store.current === fresh && window.firstResponder === fresh?.focusedTab?.surface
        let notRenaming = sidebarHost.renaming == nil
        if emptyAdded, let fresh, fresh !== ws1, let t = fresh.focusedTab { _ = await prompt(t); _ = await shellPID("empty-space", of: t) }
        check("a double-click on the sidebar's empty space opens exactly one workspace and gives it the keyboard; a double-click on the header, the footer, beside a row or in the gap under the last row opens none",
              empty != nil && edgesNone && gapNone && emptyAdded && once && shown && notRenaming,
              "empty=\(empty.map { "\(Int($0))" } ?? "none") gapAt=\(Int(gapY)) of \(Int(height)) edges=\(edgesNone) gap=\(gapNone) added=\(emptyAdded) once=\(once) (\(countBefore)→\(store.all.count)) shown=\(shown) renaming=\(!notRenaming)")
        for ws in store.all where ws !== ws1 { store.close(ws, force: true) }
        _ = await wait(3) { store.all.count == 1 && store.current === ws1 && window.firstResponder === extra?.surface }

        // The workspace switcher's menu is modal, so it is driven as a menu, not clicked.
        var menu = bar.makeSwitcherMenu()
        let plain = menu.items.map(\.title) == ["Workspace 1", "", "New Workspace", "Open Folder…"]
            && menu.items[0].state == .on && menu.items.allSatisfy { $0.keyEquivalent.isEmpty }
        menu.performActionForItem(at: 2) // New Workspace
        let added = await wait(3) { store.all.count == 2 && store.current !== ws1 }
        let ws2 = store.current
        if added, let t = ws2.focusedTab { _ = await prompt(t); _ = await shellPID("bar-workspace", in: window) }
        let named = bar.switcherButton.text == ws2.name
        menu = bar.makeSwitcherMenu()
        let marksCurrent = menu.items.count == 5 && menu.items[1].state == .on && menu.items[0].state == .off
        menu.performActionForItem(at: 0)
        let back = await wait(3) { store.current === ws1 }
        check("the workspace switcher lists the workspaces, marks the current one, switches and adds",
              plain && added && named && marksCurrent && back && bar.switcherButton.text == "Workspace 1",
              "plain=\(plain) added=\(added) named=\(named) marks=\(marksCurrent) back=\(back)")

        window.contentView?.layoutSubtreeIfNeeded()
        let buttons = [bar.switcherButton, bar.searchButton, bar.sidebarButton, bar.inspectorButton, bar.newTabButton, bar.settingsButton]
        let apart = buttons.indices.allSatisfy { i in buttons.indices.allSatisfy { j in i == j || !buttons[i].frame.intersects(buttons[j].frame) } }
        let frame = window.contentView?.superview
        let routed = buttons.allSatisfy { b in frame?.hitTest(frame?.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), from: b) ?? .zero) === b }
        check("the title bar's controls are laid out apart, the search is centred, and each one gets its own clicks",
              apart && routed && abs(bar.searchButton.frame.midX - bar.bounds.midX) <= 1 && bar.frames.name != nil
                && buttons.allSatisfy { $0.refusesFirstResponder },
              "apart=\(apart) routed=\(routed) searchMidX=\(Int(bar.searchButton.frame.midX)) of \(Int(bar.bounds.midX))")

        // The sidebar's second line: the git branch of the workspace's folder, read from .git.
        let gitDir = dir.appendingPathComponent("gitinfo")
        // One normal copy of the app at a time: the second finds the lock taken and learns who
        // has it; once the first is gone the lock is free again. (A test run takes none.)
        let lockFolder = dir.appendingPathComponent("lock-test")
        let first = InstanceLock.take(in: lockFolder), second = InstanceLock.take(in: lockFolder)
        if let held = first.held { close(held) }
        let third = InstanceLock.take(in: lockFolder)
        if let held = third.held { close(held) }
        check("only one normal copy of the app runs: a second finds the lock taken and who holds it",
              first.held != nil && first.holder == nil && second.held == nil && second.holder == getpid() && third.held != nil
                && !FileManager.default.fileExists(atPath: app.supportFolder.appendingPathComponent("instance.lock").path),
              "first=\(first) second=\(second) third=\(third)")
        var gitFailures = GitInfo.selfCheck(in: gitDir)
        // A branch switched while a read of its folder is still under way: the request that
        // arrives then is not lost, a second read follows and its answer is the one kept.
        let slow = GitBranches(), answer = SlowAnswer()
        slow.read = { _ in answer.take() }
        answer.set("old")
        slow.reload("/repo")
        let reading = await wait(2) { answer.waiting }
        answer.set("new")
        slow.reload("/repo")
        answer.release() // the read that looked before the switch
        answer.release() // and the one that follows it, if there is one
        let followed = await wait(3) { slow.known("/repo") == "new" }
        if !reading || !followed { gitFailures.append("a request during a read is followed by one more read (reading=\(reading), known=\(slow.known("/repo") ?? "nil"))") }
        check("git branches are read from .git (normal, worktree, detached, none)", gitFailures.isEmpty, gitFailures.joined(separator: "; "))
        if let ws3 = store.add(directory: gitDir.appendingPathComponent("slash").path) {
            if let t = ws3.focusedTab { _ = await prompt(t); _ = await shellPID("branch", in: window) }
            // Branches are read in the background: the row and the chip have theirs a moment later.
            let read = await wait(3) { app.sidebar.rootView.items.last?.branch == "feature/receipts" }
            let items = app.sidebar.rootView.items
            check("the sidebar shows a workspace's branch, or its folder when there is none",
                  read && items.last?.branch == "feature/receipts" && items.first?.branch == nil && items.first?.path == "~",
                  "\(items.map { $0.branch ?? "no branch" })")
            let header = ws3.groups.first.flatMap { ws3.view(for: $0) }.flatMap { Self.views(TabStripView.self, in: $0).first }
            let chip = await wait(3) { header?.chipText == "slash • feature/receipts" }
            // A command switched the branch without leaving the folder. A shell that reports its
            // folder only when it changes says nothing then but that the command ended.
            let head = gitDir.appendingPathComponent("slash/.git/HEAD")
            try? "ref: refs/heads/switched\n".write(to: head, atomically: true, encoding: .utf8)
            ws3.focusedTab?.surface.onEvent?(.commandFinished)
            let switched = await wait(3) { header?.chipText == "slash • switched" && app.sidebar.rootView.items.last?.branch == "switched" }
            try? "ref: refs/heads/feature/receipts\n".write(to: head, atomically: true, encoding: .utf8)
            check("a pane's header says its workspace and the branch of the folder its tab is in", chip && switched,
                  "\(header?.chipText ?? "no header") chip=\(chip) switched=\(switched)")
            store.close(ws3, force: true)
        } else {
            check("the sidebar shows a workspace's branch, or its folder when there is none", false, state())
            check("a pane's header says its workspace and the branch of the folder its tab is in", false, state())
        }
        _ = await wait(3) { store.all.count == 2 }
        store.select(ws1) // closing the third workspace showed its neighbour, the second
        _ = await wait(3) { store.current === ws1 && window.firstResponder === extra?.surface }

        // Attention. Signals are injected the way the terminal reports them (libghostty passes on
        // at most one notification a second, which a test must not depend on). `a` is the tab in
        // the background, in the second workspace; the keyboard stays in the first.
        guard let extra, extra !== a, let hidden = ws2.focusedTab, store.all.count == 2 else {
            check("a notification from a tab in the background marks it and shows a toast", false, state()); return
        }
        let toasts = app.toasts
        let keyboard = window.firstResponder
        hidden.surface.onEvent?(.notification(title: "", body: "Review the proposed changes?"))
        try? await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        check("a notification from a tab in the background marks it and shows a toast",
              hidden.attention == .notification && ws2.attention == .notification && app.sidebar.rootView.items[1].attention == 2 && app.sidebar.rootView.items[1].waiting == 1
                && toasts.toasts.map(\.tabID) == [hidden.id] && toasts.toasts.first?.title == hidden.displayTitle
                && !toasts.host.isHidden && window.firstResponder === keyboard && !app.notifier.isEnabled,
              "mark=\(hidden.attention) sidebar=\(app.sidebar.rootView.items.map(\.attention)) toasts=\(toasts.toasts.count)")
        // Beside the toast, a click still reaches the terminal behind it.
        let through = content.hitTest(content.convert(NSPoint(x: 40, y: extra.surface.bounds.height - 40), from: extra.surface))
        hidden.surface.onEvent?(.bell)
        hidden.surface.onEvent?(.notification(title: "", body: ""))
        extra.surface.onEvent?(.bell) // the tab being looked at: no mark
        check("a toast leaves the terminal clickable; a bell never hides a notification; an empty one and one from the tab in front do nothing",
              through === extra.surface && hidden.attention == .notification && toasts.toasts.count == 1 && extra.attention == .none,
              "through=\(through.map { String(describing: Swift.type(of: $0)) } ?? "nil") mark=\(hidden.attention) front=\(extra.attention)")
        if let f = toasts.host.toastFrames.first {
            let p = ToastView.closeCenter(in: f)
            click(at: NSPoint(x: p.x, y: p.y), of: toasts.host, in: window)
        }
        let closed = await wait(3) { toasts.toasts.isEmpty }
        check("closing a toast keeps the tab's mark and the keyboard where it was",
              closed && hidden.attention == .notification && window.firstResponder === keyboard && toasts.host.isHidden)
        hidden.surface.onEvent?(.notification(title: "Agent", body: "needs your input"))
        try? await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        if let f = toasts.host.toastFrames.first { click(at: NSPoint(x: f.midX, y: f.midY), of: toasts.host, in: window) }
        let went = await wait(3) { store.current === ws2 && window.firstResponder === hidden.surface && hidden.attention == .none && toasts.toasts.isEmpty }
        check("clicking a toast goes to its tab, and looking at the tab clears its mark",
              went && app.sidebar.rootView.items[1].attention == 0, "\(state()) mark=\(hidden.attention) toasts=\(toasts.toasts.count)")

        // Back in the first workspace: a bell from the second marks it lightly; a toast leaves by itself.
        store.select(ws1)
        _ = await wait(3) { store.current === ws1 }
        toasts.lifetime = .milliseconds(300)
        hidden.surface.onEvent?(.bell)
        let bellOnly = hidden.attention == .bell && toasts.toasts.isEmpty && app.sidebar.rootView.items[1].attention == 1
        hidden.surface.onEvent?(.notification(title: "Done", body: "all tests passed"))
        let appeared = toasts.toasts.count == 1
        let left = await wait(3) { toasts.toasts.isEmpty }
        toasts.lifetime = .seconds(6)
        check("a bell marks without a toast, and a toast leaves by itself while the mark stays",
              bellOnly && appeared && left && hidden.attention == .notification, "bell=\(bellOnly) appeared=\(appeared) left=\(left)")
        // Out of sight (minimised or fully covered), even the tab in front is not being looked at:
        // its notification must not be dropped. Back in sight, the mark goes. The run normally
        // counts as in sight, so that rule is switched on here and the window reported as unseen.
        toasts.dismiss(tabID: hidden.id)
        let realInSight = WorkspaceController.windowInSight
        TerminalSurfaceView.ignoreWindowOcclusion = false
        WorkspaceController.windowInSight = { _ in false }
        extra.surface.onEvent?(.notification(title: "Build", body: "finished"))
        let keptWhileUnseen = extra.attention == .notification && toasts.toasts.contains { $0.tabID == extra.id }
        TerminalSurfaceView.ignoreWindowOcclusion = true
        WorkspaceController.windowInSight = realInSight
        app.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        let clearedInSight = await wait(3) { extra.attention == .none && !toasts.toasts.contains { $0.tabID == extra.id } }
        check("a notification while the window is out of sight is kept, and looking at the tab again clears it",
              keptWhileUnseen && clearedInSight && window.firstResponder === extra.surface, "kept=\(keptWhileUnseen) cleared=\(clearedInSight)")
        // Work reports (OSC 9;4): counted per workspace, cleared when the program stops or its tab closes.
        hidden.surface.onEvent?(.progress(.busy, percent: nil))
        hidden.surface.onEvent?(.progress(.busy, percent: nil))
        extra.surface.onEvent?(.progress(.running, percent: 40))
        let counted = hidden.isWorking && ws2.workingTabs == 1 && ws1.workingTabs == 1
        // Both show: on each workspace's row, in the footer's count and on the tab. The second
        // workspace's tab also has an unread notification, and attention is what its row says.
        let rows = app.sidebar.rootView.items
        let shownWorking = rows.map(\.working) == [1, 1] && SidebarView.workingText(rows) == "2 working"
            && SidebarView.accessibilityLabel(for: rows[0]).hasSuffix(", working") && SidebarView.accessibilityLabel(for: rows[1]).hasSuffix(", needs attention")
            && tabItem(extra, ws1)?.accessibilityLabel()?.hasSuffix(", working") == true
        extra.surface.onEvent?(.progress(.none, percent: nil))
        let stopped = !extra.isWorking && ws1.workingTabs == 0
        let rowsAfter = app.sidebar.rootView.items
        let oneLeft = rowsAfter.map(\.working) == [0, 1] && SidebarView.workingText(rowsAfter) == "1 working"
            && tabItem(extra, ws1)?.accessibilityLabel()?.hasSuffix(", working") == false
        // A program that dies mid-work never says "done": the shell's next prompt, or its exit, does.
        extra.surface.onEvent?(.progress(.busy, percent: nil))
        extra.surface.onEvent?(.pwd(NSHomeDirectory()))
        let clearedAtPrompt = !extra.isWorking
        // A shell that reports its folder only when it changes (bash, fish) still marks the end
        // of every command. That alone ends the work, and takes the tab's Claude Code status.
        let statusFile = app.statusFolder.url.appendingPathComponent("\(extra.id.uuidString).json")
        try? Data(#"{"model":{"display_name":"Opus"}}"#.utf8).write(to: statusFile)
        app.statusFolder.reload()
        extra.surface.onEvent?(.progress(.busy, percent: nil))
        let before = extra.isWorking && app.statusFolder.statuses[extra.id] != nil
        extra.surface.onEvent?(.commandFinished)
        let clearedAtCommandEnd = before && !extra.isWorking && app.statusFolder.statuses[extra.id] == nil
            && !FileManager.default.fileExists(atPath: statusFile.path)
        extra.surface.onEvent?(.progress(.busy, percent: nil))
        extra.surface.onEvent?(.childExited(exitCode: 0))
        let clearedAtExit = !extra.isWorking && ws1.workingTabs == 0
        check("a tab that reports progress counts as working until it says so, returns to a prompt, or exits",
              counted && stopped && clearedAtPrompt && clearedAtCommandEnd && clearedAtExit,
              "counted=\(counted) stopped=\(stopped) prompt=\(clearedAtPrompt) commandEnd=\(clearedAtCommandEnd) exit=\(clearedAtExit)")
        check("a working tab shows on its workspace's row, in the sidebar's count and on the tab, and attention wins over it",
              shownWorking && oneLeft && SidebarView.workingText([]) == nil,
              "shown=\(shownWorking) oneLeft=\(oneLeft) rows=\(rows.map(\.working))→\(rowsAfter.map(\.working))")
        check("a notification nobody can see in the window also goes to macOS",
              AppDelegate.needsSystemNotification(appActive: false, windowInSight: true) && AppDelegate.needsSystemNotification(appActive: true, windowInSight: false)
                && !AppDelegate.needsSystemNotification(appActive: true, windowInSight: true))

        let label = SidebarView.accessibilityLabel(for: app.sidebar.rootView.items[1])
        let stillWorking = hidden.isWorking && ws2.workingTabs == 1 // the second workspace's tab, busy since above
        store.close(ws2, force: true)
        let cleared = await wait(3) { store.all.count == 1 && toasts.toasts.isEmpty && stillWorking && !hidden.isWorking }
        check("a marked workspace says so to VoiceOver, and closing it takes the mark away",
              label.hasSuffix("needs attention") && cleared && SidebarView.attentionText(app.sidebar.rootView.items) == nil, label)

        ws1.close(extra, force: true)
        _ = await wait(3) { ws1.groups.flatMap(\.tabs).count == 1 && window.firstResponder === a.surface && TerminalSurfaceView.pendingFrees == 0 }
        type("clear\r", in: window)
    }

    /// Sidebar groups: Group with, New Group, a group's name and colour, Remove from Group, Ungroup,
    /// where the rows are once a header is in the list, folding, the Move items and a drop. Window 1 holds "Workspace 1" alone; P
    /// and Q are opened here and closed at the end with every group and colour taken back, so it
    /// ends as it began: one workspace, the keyboard in `a`. A menu item runs its own command (no
    /// test can open a SwiftUI context menu), as a click on it does.
    func runSidebarGroups(app: AppDelegate, a: Tab) async {
        let window = app.window!, store = app.store!, host = app.sidebar!, bar = app.content.titleBar
        let rules = SidebarOrder.selfCheck() + SidebarMenu.selfCheck()
        check("the workspace list's order, row, place and menu rules hold their own checks", rules.isEmpty, rules.joined(separator: "; "))
        let names = ["Group with puts two workspaces under one header, next to each other; ⌘1…⌘9, the Workspace menu, the switcher and the saved arrangement follow the sidebar's order",
                     "rows under a group's header are where the list says: clicks 2 pt inside a row's top and bottom edges reach that row, and a double-click on the header's name puts the name field on it, where a redraw leaves it",
                     "a new group is named at once; a group's colour is the default for its workspaces and a workspace's own colour wins; one that leaves the group, or whose group is ungrouped, keeps only its own; Group with a group puts a workspace at its end; the sidebar is left as found",
                     "a name being typed is kept when its row is folded away, or when another workspace comes on screen in its place, and the title bar shows it at once; a name field on a group's header stays through a fold and an unfold",
                     "a folded group shows its header and, of its workspaces, only the one on screen; ⌘n, Next Workspace and the switcher still reach the others, and the footer still counts them; a double-click on a row below it renames that row",
                     "a notification in a folded group marks the group's header",
                     "Move Up and Move Down move a workspace among its group's, and a loose workspace or a whole group among the others; ⌘1…⌘9 follow, and an item that would move nothing is off",
                     "a workspace dropped on a row lands above or below it and takes that row's group; on a group's header, above the group or first in it; on the empty space, last in no group; a folded group that gets one not on screen, dropped or by Group with, opens, and one moved whole stays folded; one from another window is refused, and a dragged row carries only the app's own type"]
        let w1 = store.current, alone = host.rootView.place(of: w1.id)?.center // before any header
        guard store.all.count == 1, let p = store.add(), let q = store.add() else { names.forEach { check($0, false, "workspaces \(store.all.map(\.name))") }; return }
        for (ws, name) in [(p, "group-p"), (q, "group-q")] { if let t = ws.focusedTab { _ = await prompt(t); _ = await shellPID(name, of: t) } }
        let view = { host.rootView }
        /// The command of an item of a row's or a header's menu, by its titles (a submenu's first).
        func item(_ id: UUID?, _ titles: String...) -> SidebarCommand? {
            var items = id.map { view().menu(of: $0) } ?? [], found: SidebarMenuItem?
            for title in titles {
                found = items.first { $0.title == title }
                items = found?.children ?? []
            }
            return found?.command
        }
        let run = { (command: SidebarCommand?) in view().perform(command) }
        /// A group's name field opens one turn after the command that made the group.
        func fieldOn(_ id: UUID?) async -> Bool { await wait(3) { id != nil && host.renaming == id && !host.nameField.isHidden } }
        func fieldClosed() async -> Bool {
            await wait(3) { host.renaming == nil && host.nameField.isHidden && window.firstResponder === store.current.focusedTab?.surface }
        }
        let fromTop = { (x: CGFloat, y: CGFloat) in NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y) }
        let shown = { (ws: WorkspaceController) in view().items.first { $0.id == ws.id }.flatMap { SidebarView.shownColor(of: $0) } }
        let workspaceMenu = {
            NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Workspace" }?.items.filter { $0.action == #selector(AppDelegate.selectWorkspace(_:)) }.map(\.title) ?? []
        }

        // [W1, P, Q]. Q's Group with ▸ Workspace 1: a group of the two, Q just below W1, and no
        // terminal moves (a reorder of the container's views shows only in their order).
        let surfaces = [w1, p, q].flatMap { $0.groups.flatMap(\.tabs) }.map(\.surface)
        let detaches = surfaces.map(\.windowDetachCount), views = store.container.subviews
        run(item(q.id, "Group with", w1.name))
        let group = q.sidebarGroup
        let order = store.all.map { $0 === w1 ? "W1" : $0 === p ? "P" : $0 === q ? "Q" : $0.name }, listed = store.all.map(\.name)
        let joinedRows = view().rows == [.header(0), .workspace(0, indented: true), .workspace(1, indented: true), .workspace(2, indented: false)]
        let followed = SidebarOrder.isValid(store.all.map { $0.sidebarGroup?.id }) && workspaceMenu() == listed
            && bar.makeSwitcherMenu().items.map(\.title) == listed + ["", "New Workspace", "Open Folder…"] && view().items.map(\.id) == store.all.map(\.id)
            && app.savedLayout?.workspaces.map { $0.sidebarGroup?.id } == [0, 0, nil]
        let attached = surfaces.map(\.windowDetachCount) == detaches
        let viewOrder = store.container.subviews.count == views.count && zip(store.container.subviews, views).allSatisfy { $0 === $1 }
        let named = group?.name == "Group 1" && w1.sidebarGroup === group
        let opened = await fieldOn(group?.id)
        if opened { type("Dropped", in: window); post(53, chars: "\u{1b}", in: window) } // Esc only to a field: in a shell it would join the next key
        let dropped = await fieldClosed() && group?.name == "Group 1"
        command("3", in: window)
        let third = await wait(3) { store.current === p }
        command("2", in: window)
        let second = await wait(3) { store.current === q }
        check(names[0], order == ["W1", "Q", "P"] && joinedRows && followed && attached && viewOrder && named && opened && dropped && third && second,
              "order \(order) rows=\(joinedRows) menus and saved follow=\(followed) (menu \(workspaceMenu()) saved \(app.savedLayout?.workspaces.map { $0.sidebarGroup?.id } ?? [])) no terminal detached=\(attached) views in their order=\(viewOrder) named \(group?.name ?? "no group") field=\(opened) Esc dropped=\(dropped) ⌘3 P=\(third) ⌘2 Q=\(second)")

        // Header, W1, Q, P. Real clicks 2 pt inside a row's top and bottom edges, each one moving
        // the selection. A double-click on the header's name opens the field on it: the header is
        // the first row, so its middle is the fixed header's height and half its own.
        let at = { (ws: WorkspaceController) in view().place(of: ws.id)?.center ?? 0 }, edge = SidebarView.rowHeight / 2 - 2
        click(at: fromTop(host.bounds.midX, at(p) - edge), of: host, in: window)
        let pTop = await wait(3) { store.current === p }
        click(at: fromTop(host.bounds.midX, at(q) + edge), of: host, in: window)
        let qBottom = await wait(3) { store.current === q }
        click(at: fromTop(host.bounds.midX, at(p) + edge), of: host, in: window)
        let pBottom = await wait(3) { store.current === p }
        // Left of an indented row, in its indent: no row there, so the selection stays.
        click(at: fromTop(SidebarView.groupIndent, at(q)), of: host, in: window)
        try? await Task.sleep(for: .milliseconds(400))
        let indentEmpty = store.current === p
        let headerY = SidebarView.headerHeight + SidebarView.groupHeaderHeight / 2
        click(at: fromTop(SidebarView.nameLeading + 20, headerY), of: host, in: window, count: 2)
        let onHeader = await fieldOn(group?.id)
        // A redraw while the field is open (another workspace's spinner or bell makes one) leaves it
        // on the header. This one gives the group the green that Ungroup, below, must not hand on.
        run(item(group?.id, "Colour", "Green"))
        let stillOpen = onHeader && host.renaming == group?.id && !host.nameField.isHidden && shown(w1) == .green
        let headerField = host.nameField.frame, wantY = host.isFlipped ? headerY : host.bounds.height - headerY
        let headerPlaced = abs(headerField.midY - wantY) <= 1 && headerField.minX == SidebarView.nameLeading - 3
        if stillOpen { type("Fixture\r", in: window) } // only to the field: in a shell it would run
        // The drawn name too, which only the rename's own redraw brings.
        let headerRenamed = await fieldClosed() && group?.name == "Fixture" && group.flatMap { view().name(of: $0.id) } == "Fixture"
        host.beginRename(q.id)
        let qField = host.renaming == q.id && host.nameField.frame.minX == SidebarView.nameLeading + SidebarView.groupIndent - 3, qMinX = host.nameField.frame.minX
        if host.renaming == q.id { post(53, chars: "\u{1b}", in: window) }
        let qClosed = await fieldClosed() && q.name == "Workspace 3"
        check(names[1], alone == 60 && pTop && qBottom && pBottom && indentEmpty && onHeader && stillOpen && headerPlaced && headerRenamed && qField && qClosed,
              "alone at \(alone.map { "\($0)" } ?? "none") clicks P top=\(pTop) Q bottom=\(qBottom) P bottom=\(pBottom) Q's indent empty=\(indentEmpty) header field=\(onHeader) open after a redraw=\(stillOpen) at \(headerField) want midY \(wantY) renamed=\(headerRenamed) (\(group?.name ?? "-"), drawn \(group.flatMap { view().name(of: $0.id) } ?? "-")) Q's field x \(qMinX) closed=\(qClosed)")

        // New Group on P (in none, last): a header above it and its field at once. A group's blue
        // shows on P until P has its own pink; out of the group P keeps only the pink. Then P's
        // Group with ▸ Fixture puts it at the end of W1 and Q's green group, which is ungrouped while
        // a field is open on its header.
        run(item(p.id, "New Group"))
        let fresh = p.sidebarGroup
        // "Group 1": the lowest number no group has (the other one is named Fixture).
        let headed = view().rows == [.header(0), .workspace(0, indented: true), .workspace(1, indented: true), .header(2), .workspace(2, indented: true)]
            && fresh?.name == "Group 1"
        let freshField = await fieldOn(fresh?.id)
        if freshField { type("ExampleCo\r", in: window) }
        let freshNamed = await fieldClosed() && fresh?.name == "ExampleCo" && fresh.flatMap { view().name(of: $0.id) } == "ExampleCo"
        if let fresh { store.rename(fresh, to: "  ") }
        let keptName = fresh?.name == "ExampleCo"
        run(item(fresh?.id, "Colour", "Blue"))
        let firstColour = view().menu(of: p.id).first { $0.title == "Colour" }?.children.first
        let byGroup = shown(p) == .blue && p.color == nil && fresh?.color == .blue && firstColour?.title == "Same as Group" && firstColour?.ticked == true
        run(item(p.id, "Colour", "Pink"))
        let ownWins = shown(p) == .pink && view().menu(of: p.id).first { $0.title == "Colour" }?.children.filter(\.ticked).map(\.title) == ["Pink"]
        run(item(p.id, "Remove from Group"))
        let left = p.sidebarGroup == nil && p.color == .pink && shown(p) == .pink && store.all.elementsEqual([w1, q, p], by: ===)
            && store.sidebarGroups.count == 1 && !store.sidebarGroups.contains { $0 === fresh }
        run(item(p.id, "Group with", group?.name ?? "-"))
        // No name field for a group that already has a name; one would open a turn later.
        let noField = !(await wait(0.3) { host.renaming != nil })
        let joined = group != nil && p.sidebarGroup === group && store.all.elementsEqual([w1, q, p], by: ===) && shown(p) == .pink && noField
        run(item(group?.id, "Rename…")) // the header menu's own item
        let headerOpen = await fieldOn(group?.id)
        run(item(group?.id, "Ungroup"))
        let fieldEnded = await fieldClosed()
        let ungrouped = view().rows.allSatisfy { if case .workspace(_, false) = $0 { return true }; return false } && store.sidebarGroups.isEmpty
            && view().items.first?.id == w1.id && store.all.elementsEqual([w1, q, p], by: ===) && group?.name == "Fixture" && p.sidebarGroup == nil
            && shown(w1) == nil && shown(q) == nil && w1.color == nil && q.color == nil && shown(p) == .pink // the group's green went with it

        // Folding. Q's Group with ▸ Workspace 1 again: [W1, Q] are one group, P is in none and on
        // screen. Folded by the group's own command (what Collapse Group and the arrow run), never a
        // click: a click could take the keyboard from the field, which then saves by itself.
        run(item(q.id, "Group with", w1.name))
        let fold = q.sidebarGroup, foldCommand = fold.map { SidebarCommand.fold($0.id) }
        if await fieldOn(fold?.id) { post(53, chars: "\u{1b}", in: window) }
        let foldReady = await fieldClosed() && fold != nil && w1.sidebarGroup === fold && store.current === p

        // A name being typed on Q's row when the group folds: the row goes, Q does not, so what was
        // typed is kept, and the title bar has it on the same turn (a later redraw would mend a
        // stale one). Then Q on screen under the folded header, renamed while P is selected.
        host.beginRename(q.id)
        if host.renaming == q.id { type("Kept", in: window) } // only to the field: in a shell it would stay at the prompt
        let typing = await wait(3) { host.renaming == q.id && host.nameField.stringValue == "Kept" }
        run(foldCommand)
        let switcherNow = bar.makeSwitcherMenu().items.map(\.title)
        let keptOnFold = typing && q.name == "Kept" && host.renaming == nil && host.nameField.isHidden && switcherNow.contains("Kept")
            && fold?.collapsed == true && view().place(of: q.id) == nil
        let keyboardBack = await wait(3) { window.firstResponder === p.focusedTab?.surface }
        store.select(q)
        let qUnder = await wait(3) { store.current === q && view().place(of: q.id) != nil && window.firstResponder === q.focusedTab?.surface }
        host.beginRename(q.id)
        if host.renaming == q.id { type("Kept2", in: window) }
        let typing2 = await wait(3) { host.renaming == q.id && host.nameField.stringValue == "Kept2" }
        view().select(p.id)
        let keptOnSelect = await wait(max(3, NSEvent.doubleClickInterval + 1)) { q.name == "Kept2" && store.current === p && host.renaming == nil && host.nameField.isHidden && view().place(of: q.id) == nil }
        // A field on the header: the header stays through an unfold and a fold, so the field does.
        run(item(fold?.id, "Rename…"))
        let foldHeaderField = await fieldOn(fold?.id)
        run(foldCommand)
        let openUnfolded = foldHeaderField && host.renaming == fold?.id && !host.nameField.isHidden && fold?.collapsed == false
        run(foldCommand)
        let openFolded = openUnfolded && host.renaming == fold?.id && !host.nameField.isHidden && fold?.collapsed == true
        if host.renaming == fold?.id { post(53, chars: "\u{1b}", in: window) }
        let headerClosed = await fieldClosed() && fold?.name == "Group 1"
        check(names[3], foldReady && keptOnFold && keyboardBack && qUnder && typing2 && keptOnSelect && openUnfolded && openFolded && headerClosed,
              "ready=\(foldReady) typed=\(typing) kept at the fold=\(keptOnFold) (\(q.name), switcher \(switcherNow), folded=\(fold?.collapsed == true)) keyboard in P=\(keyboardBack) "
                + "Q under the header=\(qUnder) typed=\(typing2) kept when P was selected=\(keptOnSelect) (\(q.name)) header field=\(foldHeaderField) open unfolded=\(openUnfolded) open folded=\(openFolded) closed=\(headerClosed)")

        // Open again by the header's menu item, then a real click on the arrow folds the group: of
        // its workspaces only the one on screen keeps a row, and none is (P is not in it). Folding
        // selects nothing and leaves the keyboard where it was. ⌘2, Next and Previous Workspace and
        // the switcher still reach every workspace, and the footer counts all three. One click on
        // the header's name does nothing (it takes a double-click); one on the arrow unfolds.
        run(item(fold?.id, "Expand Group"))
        let openRows: [SidebarOrder.Row] = [.header(0), .workspace(0, indented: true), .workspace(1, indented: true), .workspace(2, indented: false)]
        let savedFolds = { app.savedLayout?.workspaces.compactMap(\.sidebarGroup).map { $0.collapsed.map(String.init) ?? "absent" } ?? [] }
        let openFirst = fold?.collapsed == false && view().rows == openRows && savedFolds() == ["absent", "absent"]
        let arrowAt = fromTop(SidebarView.foldX, headerY)
        click(at: arrowAt, of: host, in: window)
        let byArrow = await wait(3) { fold?.collapsed == true && view().rows == [.header(0), .workspace(2, indented: false)] }
        let selectedNothing = store.current === p && window.firstResponder === p.focusedTab?.surface && savedFolds() == ["true", "true"]
        command("2", in: window)
        let byNumber = await wait(3) { store.current === q && view().rows == [.header(0), .workspace(1, indented: true), .workspace(2, indented: false)] }
        app.nextWorkspace(nil)
        let next = await wait(3) { store.current === p && view().rows == [.header(0), .workspace(2, indented: false)] }
        app.previousWorkspace(nil)
        let previous = await wait(3) { store.current === q }
        let reached = bar.makeSwitcherMenu().items.map(\.title) == store.all.map(\.name) + ["", "New Workspace", "Open Folder…"] && workspaceMenu() == store.all.map(\.name)
            && SidebarView.countText(view().items.count) == "3 workspaces"
        click(at: fromTop(SidebarView.nameLeading + 20, headerY), of: host, in: window)
        // Past the double-click time, when a single tap that waits for a second one would come. A
        // posted lone click reaches a button here but no tap gesture (seven ways of posting it were
        // tried, 2026-11-15), so this catches a button over the name, not a single tap added there:
        // that one is on the owner's list of checks by hand.
        try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.3))
        let nameNothing = fold?.collapsed == true && host.renaming == nil && store.current === q
        // A double-click on P's row, its two clicks as they come: the first selects P and the sidebar
        // draws that; the second comes half a double-click's time later (with the default 0.5 s,
        // SwiftUI's count-2 tap took a posted second click let go 0.34 s after the first and refused
        // one let go at 0.36 s, 2026-11-15). Q's row stays the whole time, so P's row and R's below it
        // stay under the pointer: the second click renames P, selects nothing else and opens no
        // workspace. Then Q's row goes, as the fold says, and the field goes up with P's row. R is
        // opened for this and closed after it.
        let r = store.add()
        if let t = r?.focusedTab { _ = await prompt(t); _ = await shellPID("group-r", of: t) }
        store.select(q)
        let fourRows: [SidebarOrder.Row] = [.header(0), .workspace(1, indented: true), .workspace(2, indented: false), .workspace(3, indented: false)]
        let rReady = await wait(3) { r != nil && store.current === q && window.firstResponder === q.focusedTab?.surface && view().rows == fourRows }
        let pPoint = fromTop(host.bounds.midX, at(p)), countBeforeP = store.all.count, firstAt = Date(), interval = NSEvent.doubleClickInterval
        click(at: pPoint, of: host, in: window)
        let firstSelected = await wait(1, poll: .milliseconds(10)) { store.current === p && view().currentID == p.id }
        try? await Task.sleep(for: .seconds(max(0, 0.5 * interval - Date().timeIntervalSince(firstAt))))
        let rowsAtSecond = view().rows, gap = Date().timeIntervalSince(firstAt)
        click(at: pPoint, of: host, in: window, count: 2, from: 2)
        let pRenaming = await wait(1, poll: .milliseconds(10)) { host.renaming == p.id && !host.nameField.isHidden }
        let nothingElse = store.current === p && store.all.count == countBeforeP
        // Q's row is still there near the end of the time.
        try? await Task.sleep(for: .seconds(max(0, interval - 0.1 - Date().timeIntervalSince(firstAt))))
        let rowsLate = view().rows, late = Date().timeIntervalSince(firstAt)
        let afterSecond = "current \(store.current === p ? "P" : store.current === r ? "R" : store.current === q ? "Q" : store.current.name), \(countBeforeP)→\(store.all.count)"
        let lingerGone = await wait(max(3, NSEvent.doubleClickInterval + 1)) { view().rows == [.header(0), .workspace(2, indented: false), .workspace(3, indented: false)] }
        // The field's middle on P's name line, 9.5 pt above its row's middle (`placeNameField`).
        let pNameLine = at(p) - 9.5, fieldOnP = abs(host.nameField.frame.midY - (host.isFlipped ? pNameLine : host.bounds.height - pNameLine)) <= 1
        let pStillRenaming = host.renaming == p.id && store.current === p && store.all.count == countBeforeP
        if host.renaming == p.id { post(53, chars: "\u{1b}", in: window) }
        let pClosed = await fieldClosed()
        if let r { store.close(r, force: true) }
        store.select(q)
        let restored = await wait(3) { store.all.count == 3 && store.current === q && window.firstResponder === q.focusedTab?.surface }
        let doubleOnP = rReady && firstSelected && rowsAtSecond == fourRows && pRenaming && nothingElse && rowsLate == fourRows && lingerGone && fieldOnP
            && pStillRenaming && pClosed && restored
        click(at: arrowAt, of: host, in: window)
        let unfolded = await wait(3) { fold?.collapsed == false && view().rows == openRows } && store.current === q && savedFolds() == ["absent", "absent"]
        check(names[4], openFirst && byArrow && selectedNothing && byNumber && next && previous && reached && nameNothing && doubleOnP && unfolded,
              "open=\(openFirst) folded by the arrow=\(byArrow) selected nothing=\(selectedNothing) ⌘2 Q under the header=\(byNumber) next P=\(next) previous Q=\(previous) "
                + "switcher, menu and footer reach all=\(reached) a click on the name did nothing=\(nameNothing) "
                + "double-click on P: R ready=\(rReady) first selected P=\(firstSelected) rows at the second \(rowsAtSecond) after \(String(format: "%.2f", gap)) s of \(interval) "
                + "P renaming=\(pRenaming) nothing else=\(nothingElse) (\(afterSecond)) rows \(rowsLate) after \(String(format: "%.2f", late)) s "
                + "Q's row gone=\(lingerGone) field on P=\(fieldOnP) still=\(pStillRenaming) closed=\(pClosed) restored=\(restored) "
                + "unfolded by the arrow=\(unfolded) rows \(view().rows) saved folds \(savedFolds())")

        // Folded with P on screen, a notification from Q's terminal: Q has no row, so the header
        // carries its mark (what its badge and VoiceOver label are made from) and draws the badge's
        // amber. Open, the mark is Q's row's again and the header carries and draws none. Looking
        // at Q clears the mark and its toast.
        /// How many points along the header's middle line, from where its name starts to the right
        /// edge, are drawn in the waiting colour: the badge's capsule either side of its hand (the
        /// hand is in the window colour). One picture.
        func amberOnHeader() -> Int {
            guard let content = window.contentView, let image = windowImage(window, surfaces: []), let amber = ThemeColor(Palette.warning) else { return -1 }
            let rep = NSBitmapImageRep(cgImage: image), scale = CGFloat(image.width) / content.bounds.width
            return stride(from: SidebarView.nameLeading, to: host.bounds.width, by: 1).filter { x in
                let p = content.convert(fromTop(x, headerY), from: host)
                guard let c = rep.colorAt(x: Int(p.x * scale), y: Int((content.bounds.height - p.y) * scale)).flatMap({ ThemeColor($0) }) else { return false }
                return abs(Int(c.r) - Int(amber.r)) <= 40 && abs(Int(c.g) - Int(amber.g)) <= 40 && abs(Int(c.b) - Int(amber.b)) <= 40
            }.count
        }
        store.select(p)
        _ = await wait(3) { store.current === p && window.firstResponder === p.focusedTab?.surface }
        run(item(fold?.id, "Collapse Group"))
        q.focusedTab?.surface.onEvent?(.notification(title: "", body: "Fold me open?"))
        let marked = await wait(3) { q.focusedTab?.attention == .notification && view().items[1].attention == 2 }
        let marks = fold.map { view().headerMarks($0.id) } ?? (attention: -1, waiting: -1, working: -1)
        let label = SidebarView.accessibilityLabel(forGroup: fold?.name ?? "-", count: 2, folded: fold?.collapsed == true, color: fold?.color, attention: marks.attention, working: marks.working)
        var amberFolded = -1, amberOpen = -1
        let badgeDrawn = await wait(2) { amberFolded = amberOnHeader(); return amberFolded >= 4 }
        let markOnHeader = marked && fold?.collapsed == true && marks == (2, 1, 0) && label == "Group 1, group of 2, folded, needs attention"
            && SidebarView.accessibilityLabel(forGroup: "G", count: 2, folded: false, color: .blue, attention: 0, working: 0) == "G, blue, group of 2"
            && SidebarView.attentionText(view().items) == "1 needs attention" && badgeDrawn
        run(item(fold?.id, "Expand Group"))
        let openMarks = fold.map { view().headerMarks($0.id) } ?? (-1, -1, -1)
        let badgeGone = await wait(2) { amberOpen = amberOnHeader(); return amberOpen == 0 }
        let onRow = fold?.collapsed == false && openMarks == (0, 0, 0) && view().items[1].attention == 2 && badgeGone
        store.select(q)
        let looked = await wait(3) { q.focusedTab?.attention == Attention.none && view().items[1].attention == 0 && app.toasts.toasts.isEmpty }
        check(names[5], markOnHeader && onRow && looked,
              "marked=\(marked) folded header \(marks) label \"\(label)\" badge points \(amberFolded) footer \(SidebarView.attentionText(view().items) ?? "-") open header \(openMarks) badge points \(amberOpen) "
                + "Q's row \(view().items[1].attention) cleared by looking=\(looked)")

        // Moving, by the Move items. [W1, Q] are the open group, P is in none. P's Move Up steps
        // over the whole group; Q's moves it inside the group, and at the group's top it is off and
        // moves nothing; Move Group Up and Down take both. Moving selects nothing, so P is put on
        // screen first, for ⌘1 to show Q. The Move Down items bring the list back to [W1, Q, P].
        let on = { (id: UUID?, title: String) in id.flatMap { view().menu(of: $0).first { $0.title == title }?.enabled } }
        let letters = { store.all.map { $0 === w1 ? "W1" : $0 === p ? "P" : $0 === q ? "Q" : $0.name } }
        store.select(p)
        run(item(p.id, "Move Up"))
        let pUp = letters() == ["P", "W1", "Q"] && view().rows == [.workspace(0, indented: false), .header(1), .workspace(1, indented: true), .workspace(2, indented: true)]
        run(item(q.id, "Move Up"))
        let qUp = letters() == ["P", "Q", "W1"]
        let qTopOff = on(q.id, "Move Up") == false && on(q.id, "Move Down") == true
        run(item(q.id, "Move Up")) // what the off item would run: nothing moves
        let stayed = letters() == ["P", "Q", "W1"] && q.sidebarGroup === fold && w1.sidebarGroup === fold && p.sidebarGroup == nil
        let groupLastOff = on(fold?.id, "Move Group Up") == true && on(fold?.id, "Move Group Down") == false
        run(item(fold?.id, "Move Group Up"))
        let groupUp = letters() == ["Q", "W1", "P"] && view().rows == [.header(0), .workspace(0, indented: true), .workspace(1, indented: true), .workspace(2, indented: false)]
        let groupTopOff = on(fold?.id, "Move Group Up") == false && on(fold?.id, "Move Group Down") == true && on(p.id, "Move Down") == false
        command("1", in: window)
        let byNumberOne = await wait(3) { store.current === q }
        let menuAtOne = workspaceMenu()
        let followUp = menuAtOne == store.all.map(\.name) && app.savedLayout?.workspaces.map(\.name) == store.all.map(\.name)
        run(item(fold?.id, "Move Group Down"))
        let groupDown = letters() == ["P", "Q", "W1"]
        run(item(p.id, "Move Down"))
        let pDown = letters() == ["Q", "W1", "P"]
        run(item(q.id, "Move Down"))
        let qDown = letters() == ["W1", "Q", "P"] && w1.sidebarGroup === fold && q.sidebarGroup === fold && p.sidebarGroup == nil
            && workspaceMenu() == store.all.map(\.name) && store.current === q
        check(names[6], pUp && qUp && qTopOff && stayed && groupLastOff && groupUp && groupTopOff && byNumberOne && followUp && groupDown && pDown && qDown,
              "P up over the group=\(pUp) Q up inside it=\(qUp) Q's Move Up off at the group's top=\(qTopOff) and moving nothing=\(stayed) Move Group Down off last=\(groupLastOff) "
                + "group up=\(groupUp) Move Group Up and P's Move Down off=\(groupTopOff) ⌘1 Q=\(byNumberOne) menu and saved follow=\(followUp) (menu \(menuAtOne)) "
                + "group down=\(groupDown) P down over the group=\(pDown) Q down inside it=\(qDown) order \(letters())")

        // Dragging, through what a drop runs: the command `dropCommand` gives for the pointer's
        // place, as the drop's delegate asks it (no test posts a drag: a posted one starts, but
        // never reached a drop target; until 0.6.10 a real one did not either, its type undeclared,
        // which `declared` below checks). [W1, Q] are the open group, P is in none, Q on screen. P on
        // W1's lower half joins the group just below W1, on Q's upper half just above Q; on the
        // header's upper half it leaves the group, above it; on its lower half it is first in it;
        // on the empty space it goes last, in none, which leaves the list as the Move items left
        // it. The pointer is 20 pt down for Q's upper half and the header's lower half, so a row
        // measured as a 28 pt header, or a header as a 52 pt row, lands on the other side.
        // Refused: a row of another window (an id that is not this list's stands for it: a sidebar
        // asks only its own items) and nothing. A drop on a row that went meanwhile moves nothing.
        let drop = { (ws: WorkspaceController, on: UUID?, y: CGFloat) in if let command = view().dropCommand(ws.id, on: on, y: y) { view().act(command) } }
        drop(p, w1.id, 40)
        let belowW1 = letters() == ["W1", "P", "Q"] && p.sidebarGroup === fold
            && view().rows == [.header(0), .workspace(0, indented: true), .workspace(1, indented: true), .workspace(2, indented: true)]
        drop(p, fold?.id, 6)
        let aboveGroup = letters() == ["P", "W1", "Q"] && p.sidebarGroup == nil && w1.sidebarGroup === fold && q.sidebarGroup === fold
        drop(p, q.id, 20)
        let aboveQ = letters() == ["W1", "P", "Q"] && p.sidebarGroup === fold
        drop(p, fold?.id, 20)
        let firstIn = letters() == ["P", "W1", "Q"] && p.sidebarGroup === fold
        let dropFollowed = workspaceMenu() == store.all.map(\.name) && app.savedLayout?.workspaces.map(\.name) == store.all.map(\.name)
            && app.savedLayout?.workspaces.map { $0.sidebarGroup?.id } == [0, 0, 0]
        drop(p, nil, 40)
        let lastInNone = letters() == ["W1", "Q", "P"] && p.sidebarGroup == nil && w1.sidebarGroup === fold && q.sidebarGroup === fold
        // Into a folded group, P (not on screen) would have no row: the group opens. Then back, last in none.
        if let fold { store.setCollapsed(true, of: fold) }
        drop(p, fold?.id, 20)
        let intoFolded = p.sidebarGroup === fold && fold?.collapsed == false && view().place(of: p.id) != nil
        drop(p, nil, 40)
        // The same through Group with ▸ the folded group.
        if let fold { store.setCollapsed(true, of: fold); view().act(.join(p.id, fold.id)) }
        let joinedFolded = p.sidebarGroup === fold && fold?.collapsed == false && view().place(of: p.id) != nil
        drop(p, nil, 40)
        // Moved whole, a folded group stays folded (its first workspace, W1, is not on screen).
        if let fold { store.setCollapsed(true, of: fold); view().act(.step(fold.id, 1)) }
        let movedFolded = letters() == ["P", "W1", "Q"] && fold?.collapsed == true
        if let fold { view().act(.step(fold.id, -1)); store.setCollapsed(false, of: fold) }
        let backLast = letters() == ["W1", "Q", "P"] && p.sidebarGroup == nil
        // The group dragged by its header, whole: below P's row and above it again; with P in a
        // group of its own, last, then onto P's header's lower half, which puts it above P's group
        // (never into it). A row in a group (P's, and its own) and its own header refuse it. The
        // second group is made by the store, so no name field opens.
        let dropGroup = { (on: UUID?, y: CGFloat) in if let command = view().dropCommand(fold?.id, on: on, y: y) { view().act(command) } }
        dropGroup(p.id, 40)
        let groupBelowP = letters() == ["P", "W1", "Q"] && w1.sidebarGroup === fold && q.sidebarGroup === fold && p.sidebarGroup == nil
        dropGroup(p.id, 10)
        let groupAboveP = letters() == ["W1", "Q", "P"]
        let other = store.move(p, .newGroup)
        dropGroup(nil, 40)
        let groupLast = letters() == ["P", "W1", "Q"]
        dropGroup(other?.id, 20)
        let groupAboveHeader = letters() == ["W1", "Q", "P"] && p.sidebarGroup === other && w1.sidebarGroup === fold && fold?.collapsed == false
        let groupRefused = other != nil && [p.id, w1.id, q.id, fold?.id].allSatisfy { view().dropCommand(fold?.id, on: $0, y: 40) == nil }
            && view().dropCommand(fold?.id, on: other?.id, y: 20) == fold.map { .drop($0.id, on: other?.id, below: false) }
        if let other { store.ungroup(other) }
        let refused = view().dropCommand(p.id, on: w1.id, y: 10) == .drop(p.id, on: w1.id, below: false)
            && [UUID(), nil].allSatisfy { view().dropCommand($0, on: w1.id, y: 10) == nil }
        view().act(.drop(UUID(), on: w1.id, below: false))
        drop(w1, UUID(), 10)
        let movedNothing = letters() == ["W1", "Q", "P"] && w1.sidebarGroup === fold && p.sidebarGroup == nil && store.current === q
        // What a row's or a header's drag carries: one type, the app's own (a terminal takes only a
        // tab's, and text it does not get), and the item it is. The type is declared in the app's
        // Info.plist, so it is known by its name: undeclared, SwiftUI took no drop of it at all.
        let type = SidebarView.dragType.identifier, declared = UTType(type) != nil
            && (Bundle.main.infoDictionary?["UTExportedTypeDeclarations"] as? [[String: Any]])?.contains { $0["UTTypeIdentifier"] as? String == type } == true
        // A drop acts only when the data names the item this process is dragging: what a drag
        // carries reads back as its id, and anything else as none.
        let pID = p.id
        let readBack: UUID? = await withCheckedContinuation { done in
            _ = SidebarView.dragItem(pID).loadDataRepresentation(forTypeIdentifier: type) { data, _ in done.resume(returning: SidebarView.droppedID(data)) }
        }
        let stranger = UUID()
        let readsBack = readBack == pID && SidebarView.droppedID(Data("not an id".utf8)) == nil && SidebarView.droppedID(nil) == nil
            && SidebarView.isOwnDrop(Data(pID.uuidString.utf8), expected: pID) && !SidebarView.isOwnDrop(Data(stranger.uuidString.utf8), expected: pID)
            && !SidebarView.isOwnDrop(Data(pID.uuidString.utf8), expected: nil) && !SidebarView.isOwnDrop(nil, expected: pID) && !SidebarView.isOwnDrop(nil, expected: nil)
        let carried = readsBack && SidebarView.dragItem(p.id).registeredTypeIdentifiers == [type] && SidebarView.dragged == p.id
            && fold.map { SidebarView.dragItem($0.id).registeredTypeIdentifiers == [type] && SidebarView.dragged == $0.id } == true && declared
        check(names[7], belowW1 && aboveGroup && aboveQ && firstIn && dropFollowed && lastInNone && intoFolded && joinedFolded && movedFolded && backLast
                && groupBelowP && groupAboveP && groupLast && groupAboveHeader && groupRefused && refused && movedNothing && carried,
              "below W1=\(belowW1) above the group=\(aboveGroup) above Q=\(aboveQ) first in the group=\(firstIn) menu and saved follow=\(dropFollowed) last in none=\(lastInNone) "
                + "into a folded group opens it=\(intoFolded) by Group with=\(joinedFolded) moved whole stays folded=\(movedFolded) back=\(backLast) "
                + "group below P=\(groupBelowP) above P=\(groupAboveP) last=\(groupLast) above another group's header=\(groupAboveHeader) group refused=\(groupRefused) "
                + "refused=\(refused) a drop that cannot land moved nothing=\(movedNothing) carried=\(carried) declared=\(declared) (\(SidebarView.dragItem(p.id).registeredTypeIdentifiers)) order \(letters()) rows \(view().rows)")
        if let fold { store.ungroup(fold) }
        // Left as found: P's colour taken back, P and Q closed.
        store.setColor(nil, of: p)
        store.close(p, force: true)
        store.close(q, force: true)
        _ = await wait(4) { store.all.count == 1 }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        let asFound = await wait(3) { store.current === w1 && window.firstResponder === a.surface } && store.all.map(\.name) == ["Workspace 1"]
            && w1.sidebarGroup == nil && w1.color == nil && view().rows == [.workspace(0, indented: false)]
            && app.savedLayout?.workspaces.allSatisfy { $0.color == nil && $0.sidebarGroup == nil } == true
        check(names[2], headed && freshField && freshNamed && keptName && byGroup && ownWins && left && joined && headerOpen && fieldEnded && ungrouped && asFound,
              "header above P=\(headed) field=\(freshField) named=\(freshNamed) (\(fresh?.name ?? "no group"), kept through a blank name=\(keptName)) group's blue shown=\(byGroup) own pink wins=\(ownWins) left with its own=\(left) Group with ▸ \(group?.name ?? "-")=\(joined) "
                + "field on the header=\(headerOpen) ended by Ungroup=\(fieldEnded) ungrouped=\(ungrouped) left as found=\(asFound) (\(store.all.map(\.name)))")
    }

    /// A window's default layout for new workspaces (none first, then Side by side), then the
    /// layout chooser: what it shows without a default, the copy of the workspace on screen, and
    /// the default it sets and clears. Window 1 holds "Workspace 1" alone; the workspaces and the
    /// windows opened here close again and the default goes back to one pane, so it ends as it
    /// began, with the keyboard in `a`.
    func runLayouts(app: AppDelegate, a: Tab) async {
        let name = "a window's default layout is what ⌘N, the sidebar's + and a double-click on its empty space open there, each without asking; ⇧⌘N from it opens a window with a copy of the default and its first workspace in it; with no default, ⇧⌘N opens a window with none and one pane"
        let asks = "with no default, ⌘N shows the layout chooser on its window and opens nothing; another ⌘N there does nothing; Esc (Cancel) closes it, opens nothing, keeps no default and gives the keyboard back, and leaves a name being typed in the sidebar open as it is"
        let copies = "the chooser offers the workspace on screen's split tree and ratio as a copy; the arrows move the pick and Return opens it: fresh shells in the home folder, the first pane with the keyboard, the panes where its picture puts them; its name, folder and tab names stay behind, and nothing is typed; opened with the box ticked it is the window's default, which the chooser then shows as Copied layout; a folder, as from Open Folder, asks the same way under its name and opens there"
        let defaults = "Use as default: Space ticks it (a held Space only once) and Open makes the pick this window's default; ⌘N, the + and a folder then open in it without asking; ⌥⌘N asks with the default picked and ticked, and Esc keeps it whatever was picked and ticked meanwhile; unticking it there and Open clears it"
        guard let w1 = app.front, app.windows.count == 1, w1.store.all.count == 1 else {
            [name, asks, copies, defaults].forEach { check($0, false, "windows \(app.windows.count)") }
            return
        }
        let window = w1.window!, store = w1.store!, host = w1.sidebar!, ws1 = store.current
        defer { store.newWorkspaceLayout = .pane } // left as it is, every later ⌘N would open two panes
        let fromTop = { (x: CGFloat, y: CGFloat) in NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y) }
        let ones = { (layout: PaneLayout) in Array(repeating: 1, count: layout.root.tabCount) }
        var made: [WorkspaceController] = []
        /// After `open`, with window 1's default as it is now (none means one pane): one more
        /// workspace, on screen, in that layout with one tab in each pane, no sheet, and the keyboard
        /// in its first pane; "ok", or what it is instead.
        func opens(_ open: () -> Void) async -> String {
            let want = store.newWorkspaceLayout ?? .pane, before = store.all.count
            open()
            guard await wait(3, { store.all.count == before + 1 && store.current !== ws1 && !made.contains { $0 === store.current } }) else {
                return "nothing opened (\(store.all.count) workspaces)"
            }
            let ws = store.current
            made.append(ws)
            for tab in ws.groups.flatMap(\.tabs) { _ = await prompt(tab) }
            let first = ws.groups.first?.selected, shape = PaneLayout(ws.saved.root)
            let keyboard = await wait(3) { first != nil && ws.focusedTab === first && window.firstResponder === first?.surface }
            return shape == want && ws.groups.map(\.tabs.count) == ones(want) && window.attachedSheet == nil && keyboard ? "ok"
                : "\(shape), tabs \(ws.groups.map(\.tabs.count)), sheet=\(window.attachedSheet != nil), keyboard in the first pane=\(keyboard)"
        }
        /// ⇧⌘N in window 1: a second window in front, with a copy of window 1's default as it is now
        /// (none stays none) and one workspace, "Workspace 1", in it (one pane without a default),
        /// the keyboard in its first pane. That workspace then closes, and the window with it
        /// (`onEmpty`, the path `runWindows` checks). "ok", or what it is instead.
        func opensWindow() async -> String {
            let want = store.newWorkspaceLayout
            await bringToFront(w1, app: app)
            post(45, chars: "N", flags: [.command, .shift], in: window) // Shift+Cmd+N
            guard await wait(3, { app.windows.count == 2 }), let w2 = app.windows.last, let ws = w2.workspace else { return "no second window" }
            for tab in ws.groups.flatMap(\.tabs) { _ = await prompt(tab) }
            let first = ws.groups.first?.selected, shape = PaneLayout(ws.saved.root)
            let keyboard = await wait(3) { first != nil && ws.focusedTab === first && w2.window.firstResponder === first?.surface }
            let asWanted = app.front === w2 && w2.store.newWorkspaceLayout == want && w2.store.all.map(\.name) == ["Workspace 1"] && shape == want ?? .pane
                && ws.groups.map(\.tabs.count) == ones(want ?? .pane) && keyboard
            let found = "in front=\(app.front === w2), default \(w2.store.newWorkspaceLayout.map { "\($0)" } ?? "none"), workspaces \(w2.store.all.map(\.name)), \(shape), tabs \(ws.groups.map(\.tabs.count)), keyboard in the first pane=\(keyboard)"
            w2.store.close(ws, force: true)
            let closed = await wait(3) { app.windows.count == 1 }
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
            await bringToFront(w1, app: app)
            return asWanted && closed ? "ok" : "\(found), closed with its workspace=\(closed)"
        }
        let alone = { store.all.count == 1 && store.current === ws1 && window.firstResponder === a.surface }

        // No default (what a window has until one is chosen): a new window from it has none and
        // opens one pane. (What ⌘N does without a default is the chooser's, below.)
        store.newWorkspaceLayout = nil
        let noneWindow = await opensWindow()

        store.newWorkspaceLayout = PaneLayout.presets[1].layout // Side by side
        let byKey = await opens { command("n", in: window) }
        // The "+": the header's trailing 22 pt square, 6 pt from the edge.
        let byPlus = await opens { click(at: fromTop(host.bounds.width - 6 - 11, SidebarView.headerHeight / 2), of: host, in: window) }
        let empty = host.rootView.emptyCenter(height: host.bounds.height)
        let byEmpty = await opens { if let empty { click(at: fromTop(host.bounds.midX, empty), of: host, in: window, count: 2) } }
        let newWindow = await opensWindow()

        for ws in made { store.close(ws, force: true) }
        let back = await wait(4) { alone() }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        check(name, noneWindow == "ok" && byKey == "ok" && byPlus == "ok" && byEmpty == "ok" && newWindow == "ok" && back,
              "no default: ⇧⌘N: \(noneWindow). Side by side: ⌘N: \(byKey); +: \(byPlus); double-click at \(empty.map { "\(Int($0))" } ?? "no empty space"): \(byEmpty); ⇧⌘N: \(newWindow); back to Workspace 1 alone with the keyboard in a=\(back)")
        made = []

        // The layout chooser. Each of the three checks below starts from Workspace 1 alone with no
        // default and stops at its first wrong step, saying which; `tidy` then takes back whatever
        // it left (a sheet still up, the workspaces it opened), so one failure is one line.
        let frontRun = ProcessInfo.processInfo.environment["TERMSPACE_FRONT"] != nil
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let real = { (path: String) in realpath(path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? path }
        let presetNames = PaneLayout.presets.map(\.name), sideBySide = PaneLayout.presets[1].layout
        let shape = { (ws: WorkspaceController) in PaneLayout(ws.saved.root) }
        var keyed = 0, clicked = 0
        /// The chooser once its sheet is on window 1; nil when none comes. In a --front run the
        /// sheet then has the keyboard, as it has when a person presses the key.
        func chooser() async -> LayoutChooser? {
            guard await wait(3, { w1.layoutChooser.map { window.attachedSheet === $0.alert.window } == true }), let chooser = w1.layoutChooser else { return nil }
            _ = await wait(2) { !NSApp.isActive || chooser.alert.window.isKeyWindow }
            return chooser
        }
        /// Open or Cancel the way the user can right now: Return or Esc when the sheet has the
        /// keyboard (a --front run), otherwise a click on the button, since a sheet takes keys only
        /// as the key window. True once the sheet has gone and its answer was acted on.
        func answer(_ chooser: LayoutChooser, open: Bool) async -> Bool {
            let sheet = chooser.alert.window
            if NSApp.isActive, sheet.isKeyWindow {
                keyed += 1
                post(open ? 36 : 53, chars: open ? "\r" : "\u{1b}", in: sheet)
            } else {
                clicked += 1
                Self.buttons(in: sheet.contentView).first { $0.title == (open ? "Open" : "Cancel") }?.performClick(nil)
            }
            return await wait(3) { window.attachedSheet == nil && w1.layoutChooser == nil }
        }
        /// Space in the sheet, which ticks or unticks the box; `repeating` = a held Space's repeat,
        /// which does neither. With Keyboard navigation on (System Settings) Space is the focused
        /// control's, so the box is clicked instead (and a repeat is left out), and the report says so.
        func space(_ chooser: LayoutChooser, repeating: Bool = false) {
            if NSApp.isFullKeyboardAccessEnabled {
                note("layoutChooserSpace", "Keyboard navigation is on: the box was clicked, not ticked with Space")
                if !repeating { chooser.alert.suppressionButton?.performClick(nil) }
            } else {
                post(49, chars: " ", repeating: repeating, in: chooser.alert.window)
            }
        }
        /// The workspace Open made: one more than `before`, on screen, its shells at their prompts.
        func opened(after before: Int) async -> WorkspaceController? {
            guard await wait(3, { store.all.count == before + 1 && store.current !== ws1 && !made.contains { $0 === store.current } }) else { return nil }
            let ws = store.current
            made.append(ws)
            for tab in ws.groups.flatMap(\.tabs) { _ = await prompt(tab) }
            return ws
        }
        /// Takes back what a check left. True when Workspace 1 is alone again with the keyboard in `a`.
        func tidy() async -> Bool {
            for _ in 0..<3 {
                guard let sheet = window.attachedSheet else { break }
                Self.buttons(in: sheet.contentView).first { $0.title == "Cancel" }?.performClick(nil)
                _ = await wait(2) { window.attachedSheet !== sheet }
            }
            for ws in store.all where ws !== ws1 { store.close(ws, force: true) }
            made = []
            let back = await wait(4) { alone() }
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
            return back
        }
        /// For a check's detail: how Open and Cancel were pressed so far. A --front run must press
        /// every one with its key.
        let presses = { "Open and Cancel so far: \(keyed) by Return or Esc, \(clicked) by a click on the button" }

        // With no default ⌘N asks, on the window's own sheet. "ok", or the first step that is wrong.
        func asksScenario() async -> String {
            guard let base = store.add(), let tab = base.focusedTab else { return "no workspace to start from" }
            made.append(base)
            _ = await prompt(tab)
            let count = store.all.count
            command("n", in: window)
            guard let first = await chooser() else { return "⌘N showed no chooser (\(store.all.count) workspaces, a sheet=\(window.attachedSheet != nil))" }
            guard store.all.count == count, first.choice.selected == 0, !first.choice.ticked, first.alert.suppressionButton?.state == .off,
                  first.choice.entries.map(\.name) == presetNames, first.alert.messageText == "New Workspace" else {
                return "the chooser: “\(first.alert.messageText)”, \(first.choice.entries.map(\.name)), picked \(first.choice.selected), ticked=\(first.choice.ticked), \(store.all.count) workspaces"
            }
            // A sheet leaves its window's first responder alone, so "the keyboard is back" would
            // hold with nobody handing it back: it is taken away first, as for the palette.
            window.makeFirstResponder(nil)
            command("n", in: window)
            try? await Task.sleep(for: .milliseconds(400)) // the second ⌘N is handled (nothing is to change)
            guard w1.layoutChooser === first, window.attachedSheet === first.alert.window, store.all.count == count else {
                return "a second ⌘N: same chooser=\(w1.layoutChooser === first), same sheet=\(window.attachedSheet === first.alert.window), \(store.all.count) workspaces"
            }
            guard await answer(first, open: false) else { return "Esc (Cancel) left the sheet up" }
            let back = await wait(3) { window.firstResponder === tab.surface }
            guard back, store.all.count == count, store.current === base, store.newWorkspaceLayout == nil else {
                return "after Esc: keyboard back=\(back), \(store.all.count) workspaces (were \(count)), default \(store.newWorkspaceLayout.map { "\($0)" } ?? "none")"
            }
            // Cancel changes nothing: a name half typed in the sidebar is neither kept nor dropped by
            // it, and its field stays open. (The terminal taking the keyboard would end the field and
            // keep the name.) Esc in the field then drops it, as ever.
            let named = base.name
            host.beginRename(base.id)
            guard await wait(3, { host.renaming == base.id && !host.nameField.isHidden }) else { return "the sidebar's name field did not open" }
            type("Half", in: window)
            guard await wait(3, { host.nameField.stringValue == "Half" }) else { return "typing in the name field gave “\(host.nameField.stringValue)”" }
            command("n", in: window)
            guard let over = await chooser() else { return "⌘N over a name being typed showed no chooser (\(store.all.count) workspaces)" }
            guard await answer(over, open: false) else { return "Esc (Cancel) over a name being typed left the sheet up" }
            // Checked before the Esc below is posted: with the field gone that Esc would be typed into a terminal.
            guard host.renaming == base.id, !host.nameField.isHidden, host.nameField.stringValue == "Half", base.name == named, store.all.count == count else {
                return "Esc on the chooser over a name being typed: the field open=\(host.renaming == base.id) with “\(host.nameField.stringValue)”, name \(base.name) (was \(named)), \(store.all.count) workspaces (were \(count))"
            }
            _ = await wait(2) { !NSApp.isActive || window.isKeyWindow } // a real Esc goes to the key window
            post(53, chars: "\u{1b}", in: window)
            guard await wait(3, { host.renaming == nil && window.firstResponder === tab.surface }), base.name == named else {
                return "Esc in the name field after the chooser: field closed and keyboard back=\(host.renaming == nil && window.firstResponder === tab.surface), name \(base.name) (was \(named))"
            }
            return "ok"
        }
        store.newWorkspaceLayout = nil
        await bringToFront(w1, app: app)
        let asked = await asksScenario(), askedTidy = await tidy()
        check(asks, asked == "ok" && askedTidy && (!frontRun || clicked == 0), "\(asked); Workspace 1 alone again=\(askedTidy). \(presses())")

        // The copy. Its source comes from the funnel with a folder, where Open Folder's panel ends
        // (the panel can't be driven from here): the chooser under the folder's name, → → to
        // Stacked, Open. Then the source's divider goes to 30% and its tab gets a name, and ⌘N
        // offers its shape; opened with the box ticked, that shape is the window's default, a tile
        // of its own from then on. "ok", or the first step that is wrong.
        func copiesScenario() async -> String {
            let src = dir.appendingPathComponent("copy src"), stacked = PaneLayout.presets[2].layout
            try? FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            var count = store.all.count
            w1.newWorkspace(directory: src.path)
            guard let forFolder = await chooser() else { return "a folder showed no chooser (\(store.all.count) workspaces)" }
            guard forFolder.alert.messageText == "New Workspace in “copy src”", forFolder.alert.informativeText.contains(" in \(src.path). "),
                  forFolder.choice.entries.map(\.name) == presetNames else {
                return "the folder's chooser: “\(forFolder.alert.messageText)” / \(forFolder.alert.informativeText.prefix(120)) / \(forFolder.choice.entries.map(\.name))"
            }
            for _ in 0..<2 { arrow(124, NSRightArrowFunctionKey, [], in: forFolder.alert.window) }
            guard await wait(2, { forFolder.choice.selected == 2 }) else { return "→ → in the folder's chooser picked \(forFolder.choice.selected)" }
            guard await answer(forFolder, open: true), let source = await opened(after: count) else { return "Open in the folder's chooser opened nothing (\(store.all.count) workspaces)" }
            let there = await wait(4) { source.groups.flatMap(\.tabs).allSatisfy { $0.directory.map(real) == real(src.path) } }
            guard there, source.name == "copy src", source.workingDirectory == src.path, shape(source) == stacked, store.newWorkspaceLayout == nil else {
                return "the folder's workspace: \(source.name) in \(source.workingDirectory ?? "-"), shells there=\(there), \(shape(source)), default \(store.newWorkspaceLayout.map { "\($0)" } ?? "none")"
            }
            if case .split(let split) = source.root { split.ratio = 0.3 }
            // Its first tab gets a name and a host: a copy that carried a tab along would come back
            // named, remote, and with that host's ssh line typed at its prompt.
            if let tab = source.groups.first?.tabs.first { source.rename(tab, to: "kept-name"); tab.ssh = "tester@host.invalid" }
            let want = PaneLayout.split(vertical: false, ratio: 0.3, first: .pane, second: .pane)

            count = store.all.count
            command("n", in: window)
            guard let picker = await chooser() else { return "⌘N beside the source showed no chooser" }
            let sheet = picker.alert.window, picked = { picker.choice.selected }
            guard picker.choice.entries.map(\.name) == presetNames + ["Like “copy src”"], picker.choice.entries.last?.layout == want, picked() == 0 else {
                return "offered \(picker.choice.entries.map(\.name)), last \(picker.choice.entries.last.map { "\($0.layout)" } ?? "-"), picked \(picked())"
            }
            // → nine times stops on the last tile; ← goes to the window under the sheet, which
            // hands it to the sheet (a key reaches the chooser by either window); → again.
            for _ in 0..<9 { arrow(124, NSRightArrowFunctionKey, [], in: sheet) }
            let stopped = await wait(2) { picked() == 5 }, afterNine = picked()
            arrow(123, NSLeftArrowFunctionKey, [], in: window)
            let wentLeft = await wait(2) { picked() == 4 }, afterLeft = picked()
            arrow(124, NSRightArrowFunctionKey, [], in: sheet)
            let wentRight = await wait(2) { picked() == 5 }
            guard stopped, wentLeft, wentRight else { return "→×9: \(afterNine) (want 5), then ← by the window under the sheet: \(afterLeft) (want 4), then →: \(picked()) (want 5)" }
            // A ← that is not for the sheet, and one with ⌘, are passed on and move nothing.
            let passedOn = { (flags: NSEvent.ModifierFlags, number: Int) -> Bool in
                let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags.union([.numericPad, .function]), timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: number, context: nil, characters: left, charactersIgnoringModifiers: left, isARepeat: false, keyCode: 123) else { return false }
                return picker.key(event) === event && picked() == 5
            }
            let elsewhere = passedOn([], 0), withCommand = passedOn([.command], sheet.windowNumber)
            guard elsewhere, withCommand else { return "a ← for no window passed on=\(elsewhere), ⌘← passed on=\(withCommand), picked \(picked())" }
            space(picker)
            guard await wait(2, { picker.choice.ticked && picker.alert.suppressionButton?.state == .on }) else { return "Space on the copy's tile did not tick the box" }
            // A picture for the eye. The sheet's own material is not drawn this way and its text is
            // its appearance's, so it is laid over that appearance's window colour.
            var paper = NSColor.black
            sheet.effectiveAppearance.performAsCurrentDrawingAppearance { paper = NSColor.windowBackgroundColor.usingColorSpace(.deviceRGB) ?? .black }
            let shot = windowImage(sheet, surfaces: []), ink = shot.flatMap { CGContext(data: nil, width: $0.width, height: $0.height, bitsPerComponent: 8, bytesPerRow: 0,
                                                                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) }
            if let shot, let ink {
                let all = CGRect(x: 0, y: 0, width: shot.width, height: shot.height)
                ink.setFillColor(paper.cgColor)
                ink.fill(all)
                ink.draw(shot, in: all)
            }
            note("layoutChooserPicture", save(ink?.makeImage(), "layout-chooser.png") ? "layout-chooser.png" : "failed")
            guard await answer(picker, open: true), let copy = await opened(after: count) else { return "Open on the copy opened nothing (\(store.all.count) workspaces)" }

            let tabs = copy.groups.flatMap(\.tabs), first = copy.groups.first?.selected, root = copy.rootView
            let fresh = await wait(4) { tabs.allSatisfy { $0.directory.map(real) == real(home) } }
            let keyboard = await wait(3) { first != nil && copy.focusedTab === first && window.firstResponder === first?.surface }
            // Where the panes are, from the top left of the workspace's view, against the picture's
            // rectangles with the divider as the gap: the upper pane has about 30% of the height.
            let placed = { copy.groups.compactMap { copy.view(for: $0) }.map { view -> CGRect in
                let r = root.convert(view.bounds, from: view)
                return CGRect(x: r.minX, y: root.isFlipped ? r.minY : root.bounds.height - r.maxY, width: r.width, height: r.height)
            } }
            let drawn = { want.rects(in: CGRect(origin: .zero, size: root.bounds.size), gap: 8) }
            let near = { (x: CGRect, y: CGRect) in abs(x.minX - y.minX) <= 2 && abs(x.minY - y.minY) <= 2 && abs(x.width - y.width) <= 2 && abs(x.height - y.height) <= 2 }
            window.layoutIfNeeded()
            let inPlace = await wait(3) { placed().count == drawn().count && zip(placed(), drawn()).allSatisfy(near) }
            guard shape(copy) == want, copy.groups.map(\.tabs.count) == [1, 1], fresh, copy.workingDirectory == home, copy.name.hasPrefix("Workspace "),
                  tabs.allSatisfy({ $0.customTitle == nil && $0.ssh == nil && $0.pendingInput == nil && !$0.surface.visibleText().contains("host.invalid") }),
                  keyboard, inPlace, store.newWorkspaceLayout == want else {
                return "the copy: \(shape(copy)), tabs \(copy.groups.map(\.tabs.count)), \(copy.name) in \(copy.workingDirectory ?? "-"), shells in home=\(fresh) (\(tabs.map { $0.directory ?? "-" })), "
                    + "tab names \(tabs.map { $0.customTitle ?? "none" }), hosts \(tabs.map { $0.ssh ?? "none" }), the host typed=\(tabs.contains { $0.surface.visibleText().contains("host.invalid") }), keyboard in the first pane=\(keyboard), panes at \(placed().map { "\($0)" }) want \(drawn().map { "\($0)" }), default \(store.newWorkspaceLayout.map { "\($0)" } ?? "none")"
            }
            // The default is no preset now: ⌥⌘N shows it as a tile of its own, picked and ticked. The
            // workspace on screen is in that very layout, so there is no "Like" tile beside it.
            count = store.all.count
            post(45, chars: "n", flags: [.command, .option], in: window) // ⌥⌘N
            guard let kept = await chooser() else { return "⌥⌘N with the copy as the default showed no chooser (\(store.all.count) workspaces)" }
            let asCopied = kept.choice.entries.map(\.name) == presetNames + ["Copied layout"] && kept.choice.entries.last?.layout == want
                && kept.choice.selected == 5 && kept.choice.defaultIndex == 5 && kept.choice.ticked
            guard await answer(kept, open: false), asCopied, store.newWorkspaceLayout == want, store.all.count == count else {
                return "⌥⌘N with the copy as the default: \(kept.choice.entries.map(\.name)), picked \(kept.choice.selected), default at \(kept.choice.defaultIndex.map(String.init) ?? "none"), ticked=\(kept.choice.ticked), \(store.all.count) workspaces (were \(count))"
            }
            return "ok"
        }
        store.newWorkspaceLayout = nil
        let copiedAs = await copiesScenario(), copiedTidy = await tidy()
        check(copies, copiedAs == "ok" && copiedTidy && (!frontRun || clicked == 0), "\(copiedAs); Workspace 1 alone again=\(copiedTidy). \(presses())")

        // The default, set and cleared from the chooser. "ok", or the first step that is wrong.
        func defaultsScenario() async -> String {
            let none = { store.newWorkspaceLayout.map { "\($0)" } ?? "none" }
            var count = store.all.count
            command("n", in: window)
            guard let setter = await chooser() else { return "⌘N showed no chooser" }
            arrow(124, NSRightArrowFunctionKey, [], in: setter.alert.window)
            guard await wait(2, { setter.choice.selected == 1 }) else { return "→ picked \(setter.choice.selected)" }
            space(setter)
            guard await wait(2, { setter.choice.selected == 1 && setter.choice.ticked && setter.alert.suppressionButton?.state == .on }) else {
                return "Space on Side by side: ticked=\(setter.choice.ticked), the box on=\(setter.alert.suppressionButton?.state == .on)"
            }
            // A held Space is one press: its repeat ticks nothing, so the Space after it unticks (it
            // would tick again had the repeat counted), and one more ticks.
            space(setter, repeating: true)
            space(setter)
            let heldOnce = await wait(2) { !setter.choice.ticked && setter.alert.suppressionButton?.state == .off }
            space(setter)
            guard heldOnce, await wait(2, { setter.choice.ticked && setter.alert.suppressionButton?.state == .on }) else {
                return "a Space repeat, then Space: unticked=\(heldOnce) (a repeat that counted leaves it ticked); one more Space: ticked=\(setter.choice.ticked)"
            }
            guard await answer(setter, open: true), let first = await opened(after: count), shape(first) == sideBySide, store.newWorkspaceLayout == sideBySide else {
                return "Open with the box ticked: \(store.all.count) workspaces, on screen \(shape(store.current)), default \(none())"
            }
            // From now on nothing asks: `opens` wants the default's shape and no sheet.
            let byKey = await opens { command("n", in: window) }
            guard byKey == "ok" else { return "⌘N with the default set: \(byKey)" }
            let byPlus = await opens { click(at: fromTop(host.bounds.width - 6 - 11, SidebarView.headerHeight / 2), of: host, in: window) }
            guard byPlus == "ok" else { return "the + with the default set: \(byPlus)" }
            // A folder too, where Open Folder's panel ends: in the default, and in that folder.
            let folder = dir.appendingPathComponent("default folder")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let byFolder = await opens { w1.newWorkspace(directory: folder.path) }, inFolder = store.current
            let there = await wait(4) { inFolder.groups.flatMap(\.tabs).allSatisfy { $0.directory.map(real) == real(folder.path) } }
            guard byFolder == "ok", there, inFolder.name == "default folder", inFolder.workingDirectory == folder.path else {
                return "a folder with the default set: \(byFolder), \(inFolder.name) in \(inFolder.workingDirectory ?? "-"), shells there=\(there)"
            }

            count = store.all.count
            post(45, chars: "n", flags: [.command, .option], in: window) // ⌥⌘N
            guard let again = await chooser() else { return "⌥⌘N with a default showed no chooser (\(store.all.count) workspaces)" }
            guard again.choice.selected == 1, again.choice.defaultIndex == 1, again.choice.ticked, again.alert.suppressionButton?.state == .on,
                  again.choice.entries.map(\.name) == presetNames else {
                return "⌥⌘N's chooser: picked \(again.choice.selected), default at \(again.choice.defaultIndex.map(String.init) ?? "none"), ticked=\(again.choice.ticked), \(again.choice.entries.map(\.name))"
            }
            // Cancel applies nothing, not even another tile picked and ticked meanwhile: → to Stacked,
            // Space, then Esc.
            arrow(124, NSRightArrowFunctionKey, [], in: again.alert.window)
            let moved = await wait(2) { again.choice.selected == 2 && !again.choice.ticked }
            space(again)
            guard moved, await wait(2, { again.choice.selected == 2 && again.choice.ticked && again.alert.suppressionButton?.state == .on }) else {
                return "→ and Space on ⌥⌘N's chooser: picked \(again.choice.selected), ticked=\(again.choice.ticked)"
            }
            guard await answer(again, open: false), store.newWorkspaceLayout == sideBySide, store.all.count == count else {
                return "Esc on ⌥⌘N's chooser with Stacked picked and ticked: \(store.all.count) workspaces (were \(count)), default \(none())"
            }

            post(45, chars: "n", flags: [.command, .option], in: window)
            guard let clearer = await chooser() else { return "the second ⌥⌘N showed no chooser" }
            let box = clearer.alert.suppressionButton
            // Space unticks; a click on the box (its own action, as the mouse) ticks; Space unticks again.
            space(clearer)
            let off = await wait(2) { !clearer.choice.ticked && box?.state == .off }
            box?.performClick(nil)
            let on = await wait(2) { clearer.choice.ticked && box?.state == .on }
            space(clearer)
            let offAgain = await wait(2) { !clearer.choice.ticked && box?.state == .off }
            guard off, on, offAgain, clearer.choice.selected == 1 else { return "on the default's tile: Space unticked=\(off), a click on the box ticked=\(on), Space unticked again=\(offAgain)" }
            guard await answer(clearer, open: true), let last = await opened(after: count), shape(last) == sideBySide, store.newWorkspaceLayout == nil else {
                return "Open with the default's box unticked: \(store.all.count) workspaces, on screen \(shape(store.current)), default \(none())"
            }
            return "ok"
        }
        store.newWorkspaceLayout = nil
        let defaulted = await defaultsScenario(), defaultedTidy = await tidy()
        check(defaults, defaulted == "ok" && defaultedTidy && (!frontRun || clicked == 0), "\(defaulted); Workspace 1 alone again=\(defaultedTidy). \(presses())")
        note("layoutChooserAnswers", presses())
    }

    /// Start Claude Here and Start Codex Here type a plain `claude` and `codex` in a new tab and run
    /// nothing (the stand-ins would write claude-args.txt and codex-args.txt). A layout saved by 0.6.6,
    /// whose workspaces could carry a kit set, still reads.
    func runStartHere(app: AppDelegate) async {
        // 0.6.6 wrote what this version writes, plus `kitSet` on a workspace with a set.
        let today = (try? JSONEncoder().encode(SavedLayout(workspaces: [SavedWorkspace(name: "k", root: .group(tabs: [SavedTab()], selected: 0))])))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var layout066 = today ?? [:]
        if var workspaces = layout066["workspaces"] as? [[String: Any]], !workspaces.isEmpty {
            workspaces[0]["kitSet"] = "6B2F1C1E-0000-4000-8000-000000000001"
            layout066["workspaces"] = workspaces
        }
        let read = (try? JSONSerialization.data(withJSONObject: layout066)).flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) }
        check("a layout saved by 0.6.6 with a workspace's kit set still reads, its workspace whole",
              (layout066["workspaces"] as? [[String: Any]])?.first?["kitSet"] != nil && read?.workspaces.map(\.name) == ["k"],
              "read \(read.map { "\($0.workspaces.count) workspace(s)" } ?? "nothing")")
        let name = "Start Claude Here and Start Codex Here each open a tab with claude or codex typed, and run nothing"
        guard let w1 = app.front, let ws = w1.workspace else { check(name, false, "no window"); return }
        await bringToFront(w1, app: app)
        let real = dir.appendingPathComponent("real-ai-ran.txt"), squeezed = { (text: String) in text.filter { !$0.isWhitespace } }
        var results: [String] = []
        for (start, program, file) in [(app.startClaudeHere, AIResume.claude, "claude-args.txt"), (app.startCodexHere, AIResume.codex, "codex-args.txt")] {
            let args = dir.appendingPathComponent(file), before = (try? Data(contentsOf: args), try? Data(contentsOf: real))
            let tabs = ws.groups.flatMap(\.tabs).count
            start(nil)
            let opened = ws.groups.flatMap(\.tabs).last, want = NewTask.word(program)
            let typed = await wait(8) { opened.map { squeezed($0.surface.visibleText()).contains(squeezed(want)) } ?? false }
            try? await Task.sleep(for: .milliseconds(800))
            let ran = (try? Data(contentsOf: args)) != before.0 || (try? Data(contentsOf: real)) != before.1
            results.append("\(file.prefix(6)) tabs \(tabs)→\(ws.groups.flatMap(\.tabs).count) typed=\(typed) ran=\(ran)")
            if ws.groups.flatMap(\.tabs).count != tabs + 1 || !typed || ran { results.append("FAILED") }
            if let opened { _ = await prompt(opened); ws.close(opened, force: true) }
        }
        check(name, !results.contains("FAILED"), results.joined(separator: "; "))
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
    }

    /// Settings › Claude Tools and the sidebar's Claude tools: the reader and the pins' setting on made-up
    /// files; in the app, the default pins in the sidebar; a click types into a plain shell nothing
    /// (a toast says why) and into a tab where a stand-in Claude Code runs its command with no Return;
    /// the pins edited in Settings are what the sidebar shows.
    func runTools(app: AppDelegate) async {
        let pure = ClaudeTools.selfCheck(in: dir)
        let old = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 13}"#.utf8))
        let edited = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"pinnedTools": ["/a", 5, "/b\nrm x", "/c", "/a"]}"#.utf8))
        let settingsRight = old?.pinnedTools == nil && old?.pinnedCommands == ClaudeTools.defaultPins
            && edited?.pinnedTools == ["/a", "/b\nrm x", "/c", "/a"] && edited?.pinnedCommands == ["/a", "/c"]
        check("tools: the reader lists Claude Code's own, your own and each plugin's skills and commands; a pin types only a plain command; a settings file without pins gives the defaults, one bad entry drops only itself, a repeated one shows once",
              pure.isEmpty && settingsRight, pure.joined(separator: "; ") + " old=\(old?.pinnedCommands ?? []) edited=\(edited?.pinnedCommands ?? [])")

        let name = "tools: the sidebar shows the pins; a click types nothing into a plain shell or a busy Claude Code and says why, and types the command into an idle Claude Code tab without Return; pins edited in Settings › Claude Tools are the sidebar's"
        guard let w1 = app.front, let ws = w1.workspace, let plain = ws.focusedTab else { check(name, false, "no window"); return }
        await bringToFront(w1, app: app)
        let fm = FileManager.default, q = AIResume.shellQuoted, squeezed = { (text: String) in text.filter { !$0.isWhitespace } }
        let defaults = w1.sidebar.rootView.tools, folders = app.claudeFolders
        _ = await prompt(plain)
        let toastsBefore = Set(app.toasts.toasts.map(\.id))
        w1.sidebarCommand(.tool("/code-review"))
        let toldWhy = await wait(3) { app.toasts.toasts.contains { $0.title == "Couldn't find Claude Code in this tab" && !toastsBefore.contains($0.id) } }
        // That click read Claude Code's folders again, which a test run never does with the user's.
        let unread = app.claudeFolders == folders
        let plainTyped = squeezed(plain.surface.visibleText()).contains("/code-review")
        // A stand-in Claude Code: the file Claude Code keeps for its process, then it waits for a line.
        let config = dir.appendingPathComponent("tools claude", isDirectory: true), got = dir.appendingPathComponent("tools-got.txt")
        try? fm.createDirectory(at: config.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("tools-fake-claude")
        try? Data(#"""
            printf '{"pid":%s,"sessionId":"11111111-2222-3333-4444-555555555555","cwd":"/tmp","startedAt":%s000}' "$$" "$(date +%s)" > "$1/sessions/$$.json"
            read x
            printf '%s' "$x" > "$2"

            """#.utf8).write(to: script)
        app.claudeFolders = [config]
        let claudeTab = ws.addTab()
        var typed = false, ran = true, toldBusy = false, busyTyped = true
        if let claudeTab {
            _ = await prompt(claudeTab)
            claudeTab.surface.type("sh \(q(script.path)) \(q(config.path)) \(q(got.path))", run: true)
            _ = await wait(5) { ((try? fm.contentsOfDirectory(atPath: config.appendingPathComponent("sessions").path)) ?? []).contains { $0.hasSuffix(".json") } }
            ws.focus(claudeTab)
            // Marked busy, it may be asking a question a key answers: nothing typed, a toast says
            // why. Idle, at its prompt: typed.
            let session = ((try? fm.contentsOfDirectory(at: config.appendingPathComponent("sessions"), includingPropertiesForKeys: nil)) ?? []).first { $0.pathExtension == "json" }
            let mark = { (status: String) in
                guard let session, var doc = (try? Data(contentsOf: session)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else { return }
                doc["status"] = status
                try? JSONSerialization.data(withJSONObject: doc).write(to: session)
            }
            mark("busy")
            let busyBefore = Set(app.toasts.toasts.map(\.id))
            w1.sidebarCommand(.tool("/code-review"))
            toldBusy = await wait(3) { app.toasts.toasts.contains { $0.title == "Claude Code is working in this tab" && !busyBefore.contains($0.id) } }
            busyTyped = squeezed(claudeTab.surface.visibleText()).hasSuffix("/code-review")
            mark("idle")
            w1.sidebarCommand(.tool("/code-review"))
            typed = await wait(5) { squeezed(claudeTab.surface.visibleText()).hasSuffix("/code-review") }
            try? await Task.sleep(for: .milliseconds(800))
            ran = fm.fileExists(atPath: got.path)
            _ = save(windowImage(w1.window, surfaces: ws.groups.flatMap(\.tabs).map(\.surface)), "claude-tools.png")
            ws.close(claudeTab, force: true)
        }
        app.claudeFolders = folders
        // Settings › Claude Tools: a picture for a person to look at; pins changed there are the sidebar's.
        let was = app.settingsWindow.pane
        app.showSettings(nil)
        app.settingsWindow.select(.tools)
        try? await Task.sleep(for: .milliseconds(600))
        _ = save(windowImage(app.settingsWindow.window, surfaces: []), "tools-pane.png")
        app.settingsWindow.apply { $0.pinnedTools = ["/model", "/amar-kit:ship"] }
        app.applySettings()
        let followed = await wait(3) { w1.sidebar.rootView.tools == ["/model", "/amar-kit:ship"] }
        // Thirty pins scroll in a panel at most 3½ rows high: the list keeps its empty space, and a
        // double-click there still opens a workspace.
        let many = (1...30).map { "/tool\($0)" }
        app.settingsWindow.apply { $0.pinnedTools = many }
        app.applySettings()
        app.settingsWindow.window.close()
        await bringToFront(w1, app: app)
        let host = w1.sidebar!, store = w1.store!, before = store.all, countBefore = before.count
        _ = await wait(3) { host.rootView.tools == many }
        try? await Task.sleep(for: .milliseconds(300))
        let empty = host.rootView.emptyCenter(height: host.bounds.height)
        _ = save(windowImage(w1.window, surfaces: ws.groups.flatMap(\.tabs).map(\.surface)), "claude-tools-many.png")
        if let empty { click(at: NSPoint(x: host.bounds.midX, y: host.isFlipped ? empty : host.bounds.height - empty), of: host, in: w1.window, count: 2) }
        let opened = await wait(3) { store.all.count > countBefore }
        let roomy = SidebarView.toolsPanelHeight(30) == 128 && SidebarView.toolsPanelHeight(5) == 112 && SidebarView.toolsPanelHeight(0) == 0
            && empty != nil && opened
        for extra in store.all where !before.contains(where: { $0 === extra }) { store.close(extra, force: true) }
        _ = await wait(3) { store.all.count == countBefore }
        app.settingsWindow.apply { $0.pinnedTools = nil }
        app.applySettings()
        app.settingsWindow.select(was)
        app.settingsWindow.window.close()
        check(name, defaults == ClaudeTools.defaultPins && toldWhy && unread && !plainTyped && toldBusy && !busyTyped && typed && !ran && followed && roomy,
              "defaults=\(defaults) toldWhy=\(toldWhy) unread=\(unread) plainTyped=\(plainTyped) toldBusy=\(toldBusy) busyTyped=\(busyTyped) typed=\(typed) ran=\(ran) followed=\(followed) roomy=\(roomy) empty=\(empty.map { "\(Int($0))" } ?? "none") screen=\(squeezed(claudeTab?.surface.visibleText() ?? "").suffix(120))")
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
    }

    /// Termspace › About Termspace opens Settings on About, which shows the app's own Info.plist
    /// version, build and copyright (a picture of it is kept for a person to look at).
    func runAbout(app: AppDelegate) async {
        let facts = AboutPane.facts(), info = Bundle.main.infoDictionary ?? [:], was = app.settingsWindow.pane
        let item = NSApp.mainMenu?.items.first?.submenu?.items.first
        if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        try? await Task.sleep(for: .milliseconds(500))
        let shown = app.settingsWindow.pane == .about && app.settingsWindow.window.title == "About"
        _ = save(windowImage(app.settingsWindow.window, surfaces: []), "about-pane.png")
        app.settingsWindow.select(was) // Settings opens again on the pane it had
        app.settingsWindow.window.close()
        // The texts the About pane's Licences row shows are really in the app.
        let notices = AboutPane.licences.map(\.lastPathComponent)
        let carried = notices == ["LICENSE", "licenses"] && ["ghostty.txt", "gettext-libintl.txt", "freetype-FTL.txt", "simdutf.txt", "iterm2_themes.txt"]
            .allSatisfy { FileManager.default.fileExists(atPath: AboutPane.licences[1].appendingPathComponent($0).path) }
        check("Termspace › About Termspace opens Settings on About, which shows the app's own version, build and copyright, and the licence texts are in the app",
              shown && item?.title == "About Termspace" && facts.version == info["CFBundleShortVersionString"] as? String
                && facts.build == info["CFBundleVersion"] as? String && facts.copyright.hasPrefix("© ") && carried,
              "item=\(item?.title ?? "-") shown=\(shown) facts=\(facts) notices=\(notices) carried=\(carried)")
    }

    /// The command palette: ⌘/, typing, arrows, Return, a row click, the search pill, Esc and a
    /// click outside. Starts and ends with the sidebar showing and the keyboard in `a`.
    func runPalette(app: AppDelegate, a: Tab) async {
        let window = app.window!, palette = app.palette!, content = app.content!
        /// Opens with ⌘/, then takes the keyboard away from the terminal: the palette is its own
        /// window, so without this the terminal would still be the window's first responder and
        /// "the keyboard is back" below would pass even if nothing handed it back.
        func open() async -> Bool {
            command("/", in: window)
            let opened = await wait(3) { palette.isOpen && palette.panel.isVisible }
            window.makeFirstResponder(nil)
            return opened
        }
        let keyboardBack = { !palette.isOpen && !palette.panel.isVisible && window.firstResponder === a.surface }
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!), up = String(UnicodeScalar(NSUpArrowFunctionKey)!)

        let failed = PaletteSearch.selfCheck()
        check("palette search ranks matches as documented", failed.isEmpty, failed.joined(separator: "; "))

        let opened = await open()
        check("⌘/ opens the palette over the window", opened && palette.panel.frame == CommandPaletteController.frame(in: window.frame, rows: palette.results.count)
              && palette.results.count >= 10 && palette.panel.firstResponder is NSTextView, "open=\(palette.isOpen) results=\(palette.results.count)")
        // Keys go to the panel: it is the window a real key press would reach while it is open.
        type("sidebar", in: palette.panel)
        let filtered = await wait(3) { palette.query == "sidebar" && palette.results.prefix(2).map(\.title) == ["Hide Sidebar", "Move Sidebar to the Right"] }
        check("typing in the palette filters the list", filtered, "query=\(palette.query) results=\(palette.results.map(\.title))")
        post(125, chars: down, flags: [.numericPad, .function], in: palette.panel)
        let moved = await wait(3) { palette.selectedIndex == 1 && palette.list.rows.count > 1 && palette.list.rows[1].isSelected }
        post(126, chars: up, flags: [.numericPad, .function], in: palette.panel)
        post(126, chars: up, flags: [.numericPad, .function], in: palette.panel)
        let wrapped = await wait(3) { palette.selectedIndex == palette.results.count - 1 }
        post(125, chars: down, flags: [.numericPad, .function], in: palette.panel)
        _ = await wait(3) { palette.selectedIndex == 0 }
        post(36, chars: "\r", in: palette.panel)
        let ran = await wait(3) { !content.sidebarVisible && keyboardBack() }
        check("↓ ↑ move and wrap, Return runs the selected command and the keyboard is back in the terminal", moved && wrapped && ran,
              "moved=\(moved) wrapped=\(wrapped) sidebar=\(content.sidebarVisible) open=\(palette.isOpen)")

        _ = await open()
        palette.query = "show side"
        click(Self.views(PaletteRowView.self, in: palette.panel.contentView).first { $0.command.title == "Show Sidebar" }, in: palette.panel)
        let clicked = await wait(3) { content.sidebarVisible && keyboardBack() }
        check("a click on a palette row runs it and gives the keyboard back", clicked, "sidebar=\(content.sidebarVisible) open=\(palette.isOpen)")

        click(content.titleBar.searchButton, in: window)
        let byPill = await wait(3) { palette.isOpen && palette.panel.isVisible && palette.query.isEmpty }
        window.makeFirstResponder(nil)
        post(53, chars: "\u{1b}", in: palette.panel)
        let escaped = await wait(3) { keyboardBack() }
        check("the title bar's search pill opens the palette, and Esc closes it", byPill && escaped, "pill=\(byPill) esc=\(escaped)")

        _ = await open()
        palette.query = "sidebar"
        post(48, chars: "\t", in: palette.panel)
        let tabbed = await wait(3) { palette.selectedIndex == 1 }
        post(48, chars: "\u{19}", flags: [.shift], in: palette.panel) // Shift+Tab arrives as its own character
        let tabbedBack = await wait(3) { palette.selectedIndex == 0 }
        post(53, chars: "\u{1b}", in: palette.panel)
        let closedAfterTabs = await wait(3) { keyboardBack() }
        check("Tab and Shift+Tab move the palette's selection like ↓ and ↑", tabbed && tabbedBack && closedAfterTabs,
              "tab=\(tabbed) back=\(tabbedBack) closed=\(closedAfterTabs)")

        _ = await open()
        // The empty status bar, in a corner of the window: nothing there reacts to a click.
        click(at: NSPoint(x: 2, y: 2), of: content, in: window)
        let clickedAway = await wait(3) { keyboardBack() }
        check("a click outside closes the palette and runs nothing", clickedAway && content.sidebarVisible, "clickAway=\(clickedAway) sidebar=\(content.sidebarVisible)")
    }

    /// Settings: the default look, a live switch to light and back without restarting the shell,
    /// the gear, Cmd+comma, a theme swatch, every pane from its tab, and the file the second
    /// launch starts from.
    /// Starts and ends with the default settings and the keyboard in `a`.
    func runSettings(app: AppDelegate, a: Tab) async {
        let window = app.window!, d = dir.path
        let themes = Bundle.main.resourceURL!.appendingPathComponent("ghostty/themes")
        let failed = AppSettings.selfCheck(themesDirectory: themes)
        check("settings: decoding, the generated config and the theme list hold their own checks", failed.isEmpty, failed.joined(separator: "; "))
        let themeFailures = AppTheme.selfCheck()
        check("app themes: the Frost and Violet tables, their contrast and their terminal colours hold their own checks",
              themeFailures.isEmpty, themeFailures.joined(separator: "; "))

        // The terminal's background, read from the top-left pixel of its last frame (window
        // padding, so always background). Byte order differs between image kinds, so sort.
        func background() -> [UInt8] {
            guard let image = a.surface.snapshot(), let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return [] }
            return [p[0], p[1], p[2]].sorted()
        }
        // Within 10 levels a channel: a picture of a saturated colour can come back a few
        // levels off (9 seen for Frost's blue through a window picture on this Mac), and the
        // looks told apart here differ by 19 or more in at least one channel.
        func near(_ colour: [UInt8], _ want: [UInt8]) -> Bool {
            colour.count == 3 && zip(colour, want.sorted()).allSatisfy { abs(Int($0) - Int($1)) <= 10 }
        }
        // The built-in terminal theme sits on the theme's terminal colour. (Frost's and Violet's are
        // close, so this proves the colour landed; the chrome pixel below tells the themes apart.)
        func panel(_ theme: AppTheme, dark: Bool) -> [UInt8] {
            let rgb = theme.colors(dark: dark).terminal
            return [UInt8(rgb >> 16 & 0xff), UInt8(rgb >> 8 & 0xff), UInt8(rgb & 0xff)]
        }
        let dark = panel(.frost, dark: true), light = panel(.frost, dark: false)
        check("a default launch has Frost's dark look in the terminal (set through the dark theme file)", near(background(), dark), "\(background())")
        // And in the app's own colours. The pixel is inside the search pill's left edge: the
        // theme's elevated colour. A window picture gives colours a little off, so the themes are
        // told apart by how much greener than red it is: Frost's #19273d by 14, Violet's #27213d by -6.
        let bar = app.content.titleBar, pill = bar.searchButton
        let themePoint = NSPoint(x: 3, y: pill.bounds.midY), edgePoint = NSPoint(x: bar.bounds.maxX - 5, y: bar.bounds.midY)
        let greenness = { (c: ThemeColor?) in c.map { Int($0.g) - Int($0.r) } ?? -1000 }
        let frostChrome = ChromeColors(AppTheme.frost.colors(dark: true)), violetChrome = ChromeColors(AppTheme.violet.colors(dark: true))
        let frostEdge = chromePixel(at: themePoint, of: pill, in: window)
        // A selection colour of the user's own starts from the theme's selection pair.
        let selection = SettingsView.selectionStart, selectionContrast = AppTheme.contrast(selection.text.rgb, selection.background.rgb)
        check("a default launch wears Frost: the app's colours are its table and the window is drawn in its blue",
              app.settings.appTheme == .frost && Palette.current == frostChrome && frostEdge?.isDark == true && greenness(frostEdge) >= 8
                && selection.background.hex == "#29466e" && selectionContrast >= 4.5,
              "theme=\(app.settings.appTheme) window pixel \(frostEdge?.hex ?? "no picture") selection \(selection.text.hex) on \(selection.background.hex) \(String(format: "%.1f", selectionContrast)):1")

        // The app theme, switched live: Violet recolours the app and, through the built-in
        // theme file, the open terminal; Frost brings both back. The shell runs on.
        let pidTheme = await runInShell("echo $$ > '\(d)/pid-theme.txt'", expecting: "pid-theme.txt", in: window)
        app.settingsWindow.apply { $0.appTheme = .violet }
        app.applySettings()
        let wentViolet = await wait(3) { near(background(), panel(.violet, dark: true)) }
        let violetColours = Palette.current == violetChrome
        let violetEdge = chromePixel(at: themePoint, of: pill, in: window)
        let pidViolet = await runInShell("echo $$ > '\(d)/pid-theme-2.txt'", expecting: "pid-theme-2.txt", in: window)
        app.settingsWindow.apply { $0.appTheme = .frost }
        app.applySettings()
        let backToFrost = await wait(3) { near(background(), dark) }
        let frostAgain = chromePixel(at: themePoint, of: pill, in: window)
        check("switching the app theme to Violet and back recolours the app and the open terminal without restarting its shell",
              wentViolet && violetColours && violetEdge?.isDark == true && greenness(violetEdge) <= 0
                && backToFrost && Palette.current == frostChrome && greenness(frostAgain) >= 8
                && pidTheme != nil && pidViolet == pidTheme && app.configDiagnostics.isEmpty,
              "violet=\(wentViolet) colours=\(violetColours) pixel \(violetEdge?.hex ?? "no picture") frost=\(backToFrost) pixel \(frostAgain?.hex ?? "no picture") pid \(pidTheme ?? "-")→\(pidViolet ?? "-")")

        // A workspace's colour, picked from its row's menu: no test can open the menu, so the item's
        // own command runs, as a click on it does. Read at once: the switch to Light below draws the
        // sidebar again by itself. Then its dot in Light and in Dark, at the folder's place (x 27,
        // the middle of the glyph column) on the name's line of the row: nearest that colour's own
        // value among all ten, the warning colour and the selected row's fill (a picture gives
        // colours a little off: Red came back as e9a2ab and b95565, measured across the dot).
        // Literals, not `chrome.workspace`, which is under test. In Dark, where the folder's two
        // sides were beside the dot is the row's fill: the folder is not drawn under it. With None,
        // the glyph column along that line is again what it was: the folder's two sides, and the
        // fill between them. Rename… goes the same way first: it opens the row's name field.
        let sidebarHost = app.sidebar!, coloured = app.store.current
        let nameLine = (sidebarHost.rootView.place(of: coloured.id)?.center ?? 0) - 9.5
        /// The glyph column along the name's line, x 18 to 36 every half point, from one picture.
        func glyphLine() -> [ThemeColor?] {
            guard let content = window.contentView, let image = windowImage(window, surfaces: []) else { return [] }
            let rep = NSBitmapImageRep(cgImage: image), scale = CGFloat(image.width) / content.bounds.width
            return stride(from: 18.0, through: 36.0, by: 0.5).map { x in
                let p = content.convert(NSPoint(x: x, y: sidebarHost.isFlipped ? nameLine : sidebarHost.bounds.height - nameLine), from: sidebarHost)
                return rep.colorAt(x: Int(p.x * scale), y: Int((content.bounds.height - p.y) * scale)).flatMap { ThemeColor($0) }
            }
        }
        let dot = { glyphLine().dropFirst(18).first ?? nil } // x 27
        func alike(_ a: ThemeColor?, _ b: ThemeColor?, within: Int) -> Bool {
            guard let a, let b else { return false }
            return abs(Int(a.r) - Int(b.r)) <= within && abs(Int(a.g) - Int(b.g)) <= within && abs(Int(a.b) - Int(b.b)) <= within
        }
        func nearest(_ pixel: ThemeColor?, dark: Bool) -> UInt32? {
            let table = AppTheme.frost.colors(dark: dark)
            let candidates: [UInt32] = [0xF08A9A, 0xB73550, 0x86D9AA, 0x217B4E, 0x6EA8FF, 0x2F63D8, 0xA78BFA, 0x6D46C5, 0xE39BF0, 0xA23E9E, table.warning, table.activeSurface]
            func distance(_ c: UInt32) -> Int {
                guard let pixel else { return .max }
                return [(pixel.r, c >> 16), (pixel.g, c >> 8), (pixel.b, c)].reduce(0) { $0 + (Int($1.0) - Int($1.1 & 0xFF)) * (Int($1.0) - Int($1.1 & 0xFF)) }
            }
            return pixel == nil ? nil : candidates.min { distance($0) < distance($1) }
        }
        let folderLine = glyphLine() // the row as it was: its folder
        let fill = folderLine.dropFirst(18).first ?? nil // inside the folder: the row's fill
        let folderSides = folderLine.indices.filter { !alike(folderLine[$0], fill, within: 40) } // where its two sides are
        let colourMenu = { sidebarHost.rootView.menu(of: coloured.id).first { $0.title == "Colour" }?.children ?? [] }
        let rowMenu = sidebarHost.rootView.menu(of: coloured.id), menuRules = SidebarMenu.selfCheck()
        let menuShown = rowMenu.first?.title == "Rename…" && rowMenu.last?.title == "Close Workspace"
            && colourMenu().map(\.title) == ["None", "Red", "Green", "Blue", "Purple", "Pink"] && colourMenu().map(\.ticked) == [true, false, false, false, false, false]
        // The field comes one turn of the run loop later, as a click's does. Esc only to a field: in
        // the shell it would join the next key typed there.
        sidebarHost.rootView.perform(rowMenu.first?.command)
        let renameOpened = await wait(3) { sidebarHost.renaming == coloured.id && !sidebarHost.nameField.isHidden }
        if renameOpened { post(53, chars: "\u{1b}", in: window) } // Esc
        let renameClosed = await wait(3) { sidebarHost.renaming == nil && sidebarHost.nameField.isHidden && window.firstResponder === coloured.focusedTab?.surface }
        sidebarHost.rootView.perform(colourMenu().first { $0.title == "Red" }?.command)
        let redShown = coloured.color == .red && sidebarHost.rootView.items.first?.color == .red && colourMenu().filter(\.ticked).map(\.title) == ["Red"]
            && sidebarHost.rootView.items.first.map { SidebarView.accessibilityLabel(for: $0).hasPrefix("\($0.name), red, ") } == true
            && app.savedLayout?.workspaces.first?.color == .red
        let redNote = "own \(coloured.color?.title ?? "none") row \(sidebarHost.rootView.items.first?.color?.title ?? "none") ticked \(colourMenu().filter(\.ticked).map(\.title)) saved \(app.savedLayout?.workspaces.first?.color?.title ?? "none")"
        let pid = await runInShell("echo $$ > '\(d)/pid-settings.txt'", expecting: "pid-settings.txt", in: window)
        app.settingsWindow.apply { $0.appearance = .light }
        app.applySettings()
        let wentLight = await wait(3) { near(background(), light) }
        let lightWindow = app.settingsWindow.window.appearance?.name == .aqua
        // The app's own colours follow as well: the main window, and what is drawn in it.
        let hex = { (c: NSColor) in ThemeColor(c)?.hex ?? "-" }
        let contrast = { (a: NSColor, b: NSColor) in ThemeColor(a).flatMap { a in ThemeColor(b).map { a.contrast(with: $0) } } ?? 0 }
        let wanted = chromeColors(.frost, terminal: nil, dark: false)
        check("in Light the main window is light and the app's colours are the light ones, text readable on window and pane",
              window.appearance?.name == .aqua && Palette.window == wanted.window && Palette.pane == wanted.pane && Palette.text == wanted.text
                && ThemeColor(Palette.window)?.isDark == false
                && contrast(Palette.text, Palette.window) >= 4.5 && contrast(Palette.text, Palette.pane) >= 4.5,
              "window \(hex(Palette.window)) pane \(hex(Palette.pane)) text \(hex(Palette.text)) contrast \(contrast(Palette.text, Palette.window)), \(contrast(Palette.text, Palette.pane))")
        // Three points, each a different way of taking a colour. Just inside the search pill's
        // left end: its fill, drawn from Palette each time. The bare end of the title bar, right
        // of the last icon: the window's background, copied into a layer. The middle of the
        // sidebar, below its one row: a SwiftUI view, which only changes with a new value.
        // Light or dark is all that is asked: such a picture gives the colours a little off.
        let pillPoint = NSPoint(x: 5, y: pill.bounds.midY)
        let sidebarPoint = NSPoint(x: app.sidebar.bounds.midX, y: app.sidebar.bounds.midY)
        let lightPill = chromePixel(at: pillPoint, of: pill, in: window), lightEdge = chromePixel(at: edgePoint, of: bar, in: window)
        let lightSidebar = chromePixel(at: sidebarPoint, of: app.sidebar, in: window)
        var lightDot: ThemeColor?
        let redInLight = await wait(2) { lightDot = dot(); return nearest(lightDot, dark: false) == 0xB73550 }
        check("in Light the title bar, the window behind it and the sidebar are drawn light",
              lightPill?.isDark == false && lightEdge?.isDark == false && lightSidebar?.isDark == false,
              "pill \(lightPill?.hex ?? "no picture") window \(lightEdge?.hex ?? "no picture") sidebar \(lightSidebar?.hex ?? "no picture")")
        let stillRunning = await runInShell("echo $$ > '\(d)/pid-settings-2.txt'", expecting: "pid-settings-2.txt", in: window)
        app.settingsWindow.apply { $0.appearance = .dark }
        app.applySettings()
        let wentDark = await wait(3) { near(background(), dark) }
        check("switching to light and back recolours the open terminal without restarting its shell",
              wentLight && lightWindow && wentDark && pid != nil && stillRunning == pid && app.configDiagnostics.isEmpty && window.appearance?.name == .darkAqua,
              "light=\(wentLight) window=\(lightWindow) dark=\(wentDark) pid \(pid ?? "-")→\(stillRunning ?? "-") diagnostics=\(app.configDiagnostics)")
        let darkPill = chromePixel(at: pillPoint, of: pill, in: window), darkEdge = chromePixel(at: edgePoint, of: bar, in: window)
        let darkSidebar = chromePixel(at: sidebarPoint, of: app.sidebar, in: window)
        check("back in Dark every app colour is the default again, and the title bar, the window and the sidebar are drawn dark",
              Palette.current == frostChrome && window.appearance?.name == .darkAqua
                && darkPill?.isDark == true && darkEdge?.isDark == true && darkSidebar?.isDark == true,
              "window \(hex(Palette.window)) text \(hex(Palette.text)) pill \(darkPill?.hex ?? "no picture") window pixel \(darkEdge?.hex ?? "no picture") sidebar \(darkSidebar?.hex ?? "no picture")")
        var darkDot: ThemeColor?, redLine: [ThemeColor?] = []
        let redInDark = await wait(2) { redLine = glyphLine(); darkDot = redLine.dropFirst(18).first ?? nil; return nearest(darkDot, dark: true) == 0xF08A9A }
        let besideDot = folderSides.map { redLine.indices.contains($0) ? redLine[$0] : nil }
        let folderHidden = !besideDot.isEmpty && besideDot.allSatisfy { alike($0, fill, within: 10) }
        // None: no colour anywhere, nothing saved, and the folder is back where the dot was.
        sidebarHost.rootView.perform(colourMenu().first?.command)
        let noneShown = coloured.color == nil && sidebarHost.rootView.items.first?.color == nil && colourMenu().filter(\.ticked).map(\.title) == ["None"]
            && sidebarHost.rootView.items.first.map { !SidebarView.accessibilityLabel(for: $0).contains(", red") } == true
            && app.savedLayout?.workspaces.first?.color == nil
        var folderAgain: [ThemeColor?] = []
        let folderBack = await wait(2) {
            folderAgain = glyphLine()
            return folderSides.count >= 2 && folderAgain.count == folderLine.count && zip(folderLine, folderAgain).allSatisfy { alike($0, $1, within: 10) }
        }
        check("a workspace's colour is picked from its menu and is its row's dot, in that colour in Light and in Dark, and VoiceOver names it; with none the row keeps its folder",
              menuShown && menuRules.isEmpty && renameOpened && renameClosed && redShown && redInLight && redInDark && folderHidden && noneShown && folderBack,
              "menu=\(menuShown) \(rowMenu.map(\.title)) rules=\(menuRules) rename opened=\(renameOpened) closed=\(renameClosed) red: \(redNote) dot light \(lightDot?.hex ?? "no picture") dark \(darkDot?.hex ?? "no picture") "
                + "beside it \(besideDot.map { $0?.hex ?? "-" }.joined(separator: " ")) none=\(noneShown) own \(coloured.color?.title ?? "none") saved \(app.savedLayout?.workspaces.first?.color?.title ?? "none") folder (\(folderSides.count) side pixels) \(folderLine.map { $0?.hex ?? "-" }.joined(separator: " ")) → \(folderAgain.map { $0?.hex ?? "-" }.joined(separator: " "))")

        // A font size change reaches the generated config and the running terminal (more or fewer columns).
        let cols = { (s: String?) in Int(s?.split(separator: " ").last ?? "") ?? 0 }
        let before = await runInShell("stty size > '\(d)/size-font-1.txt'", expecting: "size-font-1.txt", in: window)
        app.settingsWindow.apply { $0.fontSize = 18 }
        app.applySettings()
        try? await Task.sleep(for: .milliseconds(400))
        let after = await runInShell("stty size > '\(d)/size-font-2.txt'", expecting: "size-font-2.txt", in: window)
        let config = (try? String(contentsOf: app.supportFolder.appendingPathComponent("ghostty/termspace.conf"), encoding: .utf8)) ?? ""
        // The second launch starts from the file the app itself saved for size 18, a block cursor
        // and New Tab moved to ⌘Y (this launch was started with a settings file of its own, see
        // scripts/selftest.sh).
        app.settingsWindow.apply { $0.cursorStyle = .block; $0.shortcuts = ["tab.new": "cmd+y"] }
        app.applySettings()
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("settings-fixture.json"))
        try? FileManager.default.copyItem(at: dir.appendingPathComponent("settings.json"), to: dir.appendingPathComponent("settings-fixture.json"))
        let bad = dir.appendingPathComponent("bad-settings.json")
        try? "{ \"fontSize\": 15, \"cursorStyle\": ".write(to: bad, atomically: true, encoding: .utf8) // cut off mid-way
        // The same for a settings file far too big to be one (good settings, padded).
        let huge = dir.appendingPathComponent("huge-settings.json")
        try? Data(("{ \"fontSize\": 15 }" + String(repeating: " ", count: largestOwnFile)).utf8).write(to: huge)
        let keptAside = AppSettings.load(from: bad) == AppSettings() && !FileManager.default.fileExists(atPath: bad.path)
            && FileManager.default.fileExists(atPath: bad.appendingPathExtension("unreadable").path)
            && AppSettings.load(from: huge) == AppSettings() && FileManager.default.fileExists(atPath: huge.appendingPathExtension("unreadable").path)
        app.settingsWindow.apply { $0.fontSize = 13; $0.cursorStyle = .bar; $0.shortcuts = [:] }
        app.applySettings()
        check("a bigger font reaches the config and the open terminal",
              config.contains("font-size = 18") && cols(before) > 0 && cols(after) < cols(before) && app.settings.fontSize == 13,
              "columns \(cols(before))→\(cols(after))")
        check("the app saves its settings, and a settings file with a typo is kept aside, not overwritten",
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("settings-fixture.json").path) && keptAside, "keptAside=\(keptAside)")

        // The gear and Cmd+comma open the window; neither takes the keyboard out of the terminal's window.
        // The keyboard is taken out of the terminal first: Settings is its own window, so without
        // this "the keyboard is back" below could not fail.
        let settings = app.settingsWindow.window
        window.makeFirstResponder(nil)
        click(app.content.titleBar.settingsButton, in: window)
        let byGear = await wait(3) { settings.isVisible }
        try? await Task.sleep(for: .milliseconds(400)) // SwiftUI lays the theme grid out
        let host = app.settingsWindow.host
        let third = SettingsView.swatchCenter(index: 3)
        // The fourth swatch, not just any: a wrong column count in `swatchCenter` lands on another.
        let fourth = host.rootView.darkThemes.dropFirst(3).first?.name
        click(at: host.convert(third, from: nil), of: host, in: settings)
        let picked = await wait(3) { app.settings.darkTheme != nil && app.settings.darkTheme == fourth }
        let name = app.settings.darkTheme ?? "none"
        app.applySettings()
        let recoloured = await wait(3) { !near(background(), dark) }
        click(at: host.convert(SettingsView.swatchCenter(index: 0), from: nil), of: host, in: settings)
        let builtin = await wait(3) { app.settings.darkTheme == nil }
        app.applySettings()
        let restored = await wait(3) { near(background(), dark) }
        settings.close()
        let handedBack = await wait(3) { window.firstResponder === a.surface }
        check("the gear opens Settings, a click on a theme swatch recolours the terminal, and closing gives the keyboard back",
              byGear && picked && recoloured && builtin && restored && handedBack,
              "gear=\(byGear) picked=\(name) (fourth \(fourth ?? "none")) recoloured=\(recoloured) back=\(builtin && restored)")

        // Every pane opens from its tab, clicked like any control (a first click: in a background
        // run the window is not key). Each shows its own controls and no other pane's: AppKit
        // draws Appearance's System | Light | Dark, Terminal's font size stepper and Shortcuts'
        // search field, so they can be found; AI Tools has none of them and must draw something
        // (its one switch has no AppKit view, and in-process the accessibility tree is empty).
        // Terminal and AI Tools fit their height (they would scroll), the window wears the main
        // window's colours behind the title bar, the tabs and the pane, in dark and in light, a
        // taller pane opened near the bottom of the screen keeps the window on it, and on a screen
        // shorter than a pane the window is no taller than the screen with every control still in
        // reach (Terminal scrolls; Appearance's theme grid shows fewer rows, the cards above it
        // keep their size). The colours are compared with the main window's bare title bar in a
        // picture taken the same way: against the table's value a picture is up to 9 levels off,
        // and the Mac's own white window is only 10 from Frost's light one. One picture of each
        // pane in each look (settings-<pane>-<dark|light>.png). The keyboard is taken out of the
        // terminal first, so "the keyboard is back" at the end could fail.
        window.makeFirstResponder(nil)
        app.showSettings(nil)
        let reopened = await wait(3) { settings.isVisible }
        let tabsRow = app.settingsWindow.tabs, start = settings.frame, startPane = app.settingsWindow.pane, startLook = app.settings.appearance
        func marks(_ view: NSView) -> [(String, NSView)] {
            var found: [(String, NSView)] = []
            if let s = view as? NSSegmentedControl { found.append(((0..<s.segmentCount).map { s.label(forSegment: $0) ?? "" }.joined(separator: "|"), s)) }
            if let f = view as? NSTextField, f.isEditable { found.append((f.placeholderString ?? f.placeholderAttributedString?.string ?? "", f)) }
            if view is NSStepper { found.append(("stepper", view)) }
            return found + view.subviews.flatMap(marks)
        }
        let own: [SettingsPane: String] = [.appearance: "System|Light|Dark", .terminal: "stepper", .shortcuts: "Search shortcuts"]
        /// The whole window as drawn, title bar and tabs included.
        func picture() -> NSBitmapImageRep? {
            guard let frame = settings.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return nil }
            frame.cacheDisplay(in: frame.bounds, to: rep)
            return rep
        }
        /// The colour at `point` in window coordinates; a picture counts its rows from the top.
        func pixel(_ rep: NSBitmapImageRep?, _ point: NSPoint) -> ThemeColor? {
            guard let rep else { return nil }
            let scale = CGFloat(rep.pixelsWide) / settings.frame.width
            return rep.colorAt(x: Int(point.x * scale), y: Int((settings.frame.height - point.y) * scale)).flatMap { ThemeColor($0) }
        }
        func clickTab(_ pane: SettingsPane) {
            click(at: NSPoint(x: SettingsTabs.center(of: pane, width: tabsRow.bounds.width), y: tabsRow.bounds.midY), of: tabsRow, in: settings)
        }
        /// `rect` (window coordinates) inside the pane's part of the window.
        func inReach(_ rect: NSRect) -> Bool { settings.contentLayoutRect.insetBy(dx: -0.5, dy: -0.5).contains(rect) }
        var rows: [String] = [], panesOK = reopened, clamped = false, clampNote = "not tried", capped = false, capNote = "not tried", refitted = false, refitNote = "not tried"
        for look in [AppSettings.Appearance.dark, .light] {
            app.settingsWindow.apply { $0.appearance = look }
            app.applySettings()
            _ = await wait(3) { near(background(), look == .dark ? dark : light) }
            let mainWindow = chromePixel(at: edgePoint, of: bar, in: window)
            for pane in SettingsPane.allCases {
                clickTab(pane)
                let mine = own[pane]
                let opened = await wait(3) {
                    app.settingsWindow.pane == pane && (mine == nil || settings.contentView.map(marks)?.contains { $0.0 == mine } == true)
                }
                try? await Task.sleep(for: .milliseconds(250)) // the new height and SwiftUI's drawing
                let content = settings.contentView, found = content.map(marks) ?? [], layout = settings.contentLayoutRect
                let shown = mine.map { m in found.contains { $0.0 == m && layout.contains($0.1.convert($0.1.bounds, to: nil)) } } ?? true
                let others = own.filter { $0.key != pane }.values.filter { m in found.contains { $0.0 == m } }
                let host = (content === app.settingsWindow.shortcuts.host) == (pane == .shortcuts)
                let named = settings.title == pane.title && tabsRow.rootView.pane == pane && abs(layout.height - pane.height) < 0.5
                var fits = "-"
                if pane == .terminal || pane == .aiTools, let scroll = Self.views(NSScrollView.self, in: content).first, let doc = scroll.documentView {
                    // All of it in sight, and the scroll view below the tabs, not running under them.
                    let top = scroll.convert(scroll.bounds, to: nil).maxY
                    fits = (doc.frame.height <= scroll.documentVisibleRect.height + 0.5 && top <= layout.maxY + 0.5 ? "yes" : "no")
                        + ": \(Int(doc.frame.height)) in \(Int(scroll.documentVisibleRect.height)), top \(Int(top)) of \(Int(layout.maxY))"
                } else if pane == .terminal || pane == .aiTools { fits = "no scroll view" }
                let image = picture()
                let bars = settings.frame.height - layout.height
                let points = [NSPoint(x: settings.frame.width - 24, y: settings.frame.height - 14),
                              tabsRow.convert(NSPoint(x: 12, y: tabsRow.bounds.midY), to: nil), NSPoint(x: 8, y: 40)]
                let colours = points.map { pixel(image, $0) }
                let worn = colours.allSatisfy { c in
                    guard let c, let w = mainWindow else { return false }
                    return abs(Int(c.r) - Int(w.r)) <= 3 && abs(Int(c.g) - Int(w.g)) <= 3 && abs(Int(c.b) - Int(w.b)) <= 3
                }
                let scale = CGFloat(image?.pixelsWide ?? 0) / settings.frame.width
                let ink = Self.inkRatio(image?.cgImage?.cropping(to: CGRect(x: 0, y: bars * scale, width: settings.frame.width * scale, height: layout.height * scale)))
                let drawn = pane != .aiTools || ink > 0.05
                let saved = save(image?.cgImage, "settings-\(pane.rawValue)-\(look.rawValue).png")
                let ok = opened && shown && others.isEmpty && host && named && (fits == "-" || fits.hasPrefix("yes")) && worn && drawn && saved
                panesOK = panesOK && ok
                rows.append("\(pane.rawValue) \(look.rawValue)\(ok ? "" : " FAILED"): opened=\(opened) saved=\(saved) shown=\(shown) others=\(others) host=\(host) named=\(named) fits=\(fits) "
                            + "colours \(colours.map { $0?.hex ?? "-" }) main window \(mainWindow?.hex ?? "-") ink=\(String(format: "%.2f", ink)) key=\(settings.isKeyWindow)")
            }
            // Ends on AI Tools, the shortest pane. Near the bottom of the screen, Terminal would
            // grow the window downwards past the edge: it moves up instead.
            if look == .dark, let visible = settings.screen?.visibleFrame {
                settings.setFrameOrigin(NSPoint(x: settings.frame.minX, y: visible.minY + 20))
                clickTab(.terminal)
                _ = await wait(3) { app.settingsWindow.pane == .terminal && abs(settings.contentLayoutRect.height - SettingsPane.terminal.height) < 0.5 }
                clamped = settings.frame.minY >= visible.minY - 0.5 && settings.frame.maxY <= visible.maxY + 0.5
                clampNote = "frame \(settings.frame) on \(visible)"
                // A screen shorter than the panes: about what a 13-inch MacBook Air leaves at its
                // largest text size with the Dock showing. This screen is tall, so the window takes
                // the frame the controller works out for that one; each pane opens at full height first.
                let small = NSRect(x: visible.minX, y: visible.minY, width: visible.width, height: 540)
                var parts: [String] = []
                for pane in [SettingsPane.appearance, .terminal] {
                    clickTab(pane)
                    _ = await wait(3) { app.settingsWindow.pane == pane && abs(settings.contentLayoutRect.height - pane.height) < 0.5 }
                    /// How far the first scroll view's top is below the top of the pane.
                    func scrollDepth() -> CGFloat {
                        Self.views(NSScrollView.self, in: settings.contentView).first.map { settings.contentLayoutRect.maxY - $0.convert($0.bounds, to: nil).maxY } ?? -1
                    }
                    try? await Task.sleep(for: .milliseconds(250)) // SwiftUI lays the full pane out
                    let fullDepth = scrollDepth()
                    let frame = SettingsWindowController.fitted(settings.frame, height: settings.frame.height, on: small)
                    settings.setFrame(frame, display: true)
                    try? await Task.sleep(for: .milliseconds(250)) // SwiftUI lays the shorter pane out
                    let content = settings.contentView, scroll = Self.views(NSScrollView.self, in: content).first
                    let scrollRect = scroll.map { $0.convert($0.bounds, to: nil) } ?? .zero
                    let reach: Bool
                    if pane == .appearance {
                        // Its controls in the window, and the grid too, only shorter: it starts
                        // where it did, so the cards above it kept their size and nothing in them overlaps.
                        let found = content.map(marks) ?? []
                        reach = ["System|Light|Dark", "Search themes"].allSatisfy { m in found.contains { $0.0 == m && inReach($0.1.convert($0.1.bounds, to: nil)) } }
                            && scroll != nil && inReach(scrollRect) && scrollRect.height < SettingsView.gridHeight
                            && fullDepth > 0 && abs(scrollDepth() - fullDepth) <= 2
                    } else {
                        // It scrolls to what is out of sight.
                        reach = scroll.map { s in inReach(scrollRect) && (s.documentView?.frame.height ?? 0) > s.documentVisibleRect.height + 0.5 } ?? false
                    }
                    let ok = small.contains(frame) && reach
                    capped = (parts.isEmpty || capped) && ok
                    parts.append("\(pane.rawValue)\(ok ? "" : " FAILED") \(frame) scroll \(scrollRect) top \(Int(fullDepth)) -> \(Int(scrollDepth()))")
                }
                capNote = parts.joined(separator: ", ")
                // The window keeps the short screen's frame until it is told its screen, or the
                // displays, changed: then it fits this tall screen again.
                var refits: [String] = []
                for name in [NSWindow.didChangeScreenNotification, NSApplication.didChangeScreenParametersNotification] {
                    let shortFrame = SettingsWindowController.fitted(settings.frame, height: settings.frame.height, on: small)
                    settings.setFrame(shortFrame, display: true)
                    NotificationCenter.default.post(name: name, object: name == NSWindow.didChangeScreenNotification ? settings : NSApp)
                    let back = await wait(3) { abs(settings.contentLayoutRect.height - SettingsPane.terminal.height) < 0.5 }
                    refitted = (refits.isEmpty || refitted) && back && shortFrame.height <= 540
                    refits.append("\(name.rawValue)=\(back) from \(Int(shortFrame.height))")
                }
                refitNote = refits.joined(separator: ", ")
            }
        }
        app.settingsWindow.apply { $0.appearance = startLook }
        app.applySettings()
        app.settingsWindow.select(startPane)
        settings.setFrame(start, display: true)
        let lookBack = await wait(3) { near(background(), dark) }
        settings.close()
        let keyboardBack = await wait(3) { !settings.isVisible && window.firstResponder === a.surface }
        note("settings-panes", (rows + ["short screen: \(capped) \(capNote)"]).joined(separator: "\n"))
        check("every Settings pane opens from its tab with its own controls, fits, and wears the app's colours in dark and light; a taller pane keeps the window on screen, and on a short screen every control stays in reach, also after its screen or the displays change",
              panesOK && clamped && capped && refitted && lookBack && keyboardBack && app.settings.appearance == startLook && app.settingsWindow.pane == startPane,
              "clamp: \(clamped) \(clampNote); short screen: \(capped) \(capNote); refit: \(refitted) \(refitNote); back=\(lookBack) keyboard=\(keyboardBack); "
              + rows.filter { $0.contains("FAILED") }.joined(separator: "; "))
        window.makeFirstResponder(nil)
        command(",", in: window)
        let byKey = await wait(3) { settings.isVisible }
        // Cmd+W and Shift+Cmd+W must never reach the terminal or the workspace behind something in front.
        app.palette.show()
        let tabs = app.workspace.groups.flatMap(\.tabs).count
        command("w", in: window)
        let closedPalette = await wait(3) { !app.palette.isOpen }
        app.palette.show()
        post(13, chars: "W", flags: [.command, .shift], in: window)
        let closedAgain = await wait(3) { !app.palette.isOpen }
        window.makeFirstResponder(nil) // closing the palette handed the keyboard back; take it away again
        settings.close()
        let back = await wait(3) { !settings.isVisible && window.firstResponder === a.surface }
        check("Cmd+comma opens Settings; Cmd+W and Shift+Cmd+W close the palette in front, not the tab or workspace behind",
              byKey && closedPalette && closedAgain && back && app.workspace.groups.flatMap(\.tabs).count == tabs && app.store.all.count == 1,
              "key=\(byKey) palette=\(closedPalette),\(closedAgain) back=\(back)")
        // Progress reports (OSC 9;4) come through from the terminal as they are sent.
        var seen: [String] = []
        let previous = a.surface.onEvent
        a.surface.onEvent = { event in
            if case .progress(let state, let percent) = event { seen.append("\(state) \(percent.map(String.init) ?? "-")") }
            previous?(event)
        }
        type("printf '\\e]9;4;3\\a'; sleep 0.3; printf '\\e]9;4;1;40\\a'; sleep 0.3; printf '\\e]9;4;0\\a'\r", in: window)
        let reported = await wait(4) { seen.count >= 3 }
        a.surface.onEvent = previous
        check("progress reports from a program reach the app (busy, 40 percent, done)", reported && seen.prefix(3) == ["busy -", "running 40", "none -"], "\(seen)")
        type("clear\r", in: window)
    }

    /// A tab dragged onto a pane: the middle joins it, each edge splits it on that side. The drag
    /// itself can't be posted from here, so this starts where the drop lands (the pane's drop view).
    /// Starts and ends with one pane and the keyboard in `a`.
    func runDropZones(app: AppDelegate, a: Tab) async {
        let window = app.window!, ws = app.workspace!, d = dir.path
        let geometry = DropZone.selfCheck()
        check("drop zones: the middle and the four edges of a pane are told apart", geometry.isEmpty, geometry.joined(separator: "; "))
        command("t", in: window)
        guard await wait(3, { ws.groups.count == 1 && ws.groups[0].tabs.count == 2 }), let x = ws.focusedTab, x !== a else {
            check("a tab dropped on a pane's edge splits the pane on that side", false, "no second tab"); return
        }
        _ = await prompt(x)
        let pid = await shellPID("dropped", in: window)
        func dropView(of tab: Tab) -> PaneDropView? { ws.group(of: tab).flatMap { ws.view(for: $0) }.flatMap { Self.views(PaneDropView.self, in: $0).first } }
        /// Drops `x` on the pane that holds `a` and says how the two panes lie afterwards.
        func drop(_ zone: DropZone) -> String {
            guard dropView(of: a)?.onDrop?(x.id, zone) == true else { return "refused" }
            window.layoutIfNeeded()
            guard ws.groups.count == 2, let va = ws.group(of: a).flatMap({ ws.view(for: $0) }), let vx = ws.group(of: x).flatMap({ ws.view(for: $0) }) else { return "groups=\(ws.groups.count)" }
            let fa = va.convert(va.bounds, to: nil), fx = vx.convert(vx.bounds, to: nil)
            return fx.maxX <= fa.minX + 1 ? "left" : fx.minX >= fa.maxX - 1 ? "right" : fx.minY >= fa.maxY - 1 ? "top" : fx.maxY <= fa.minY + 1 ? "bottom" : "overlap"
        }
        let refusedOwnMiddle = dropView(of: a)?.canDrop?(x.id, .center) == false
        let sides = [DropZone.left, .bottom, .top, .right].map { drop($0) }
        check("a tab dropped on a pane's edge splits the pane on that side", refusedOwnMiddle && sides == ["left", "bottom", "top", "right"], "\(sides)")
        // Zoom: the pane with the keyboard alone, the other waiting behind it; once more, and both
        // are back exactly as they were.
        let outer = ws.rootView.subviews.compactMap { $0 as? SplitContainer }.first
        let ratio = outer?.split.ratio
        post(36, chars: "\r", flags: [.command, .shift], in: window) // Shift+Cmd+Return
        let zoomed = await wait(3) { ws.zoomedGroup != nil && ws.zoomedGroup === ws.group(of: x) }
        window.layoutIfNeeded()
        let xView = ws.group(of: x).flatMap { ws.view(for: $0) }
        let fills = xView.map { $0.superview === ws.rootView && abs($0.frame.width - ws.rootView.bounds.width) < 1 } ?? false
        let otherWaits = !a.surface.visible && x.surface.visible && window.firstResponder === x.surface
        post(36, chars: "\r", flags: [.command, .shift], in: window)
        let unzoomed = await wait(3) { ws.zoomedGroup == nil && a.surface.visible }
        window.layoutIfNeeded()
        let sameSplit = ws.rootView.subviews.compactMap { $0 as? SplitContainer }.first?.split.ratio == ratio && ratio != nil
        check("Shift+Cmd+Return zooms the focused pane, and again brings the others back as they were",
              zoomed && fills && otherWaits && unzoomed && sameSplit && a.surface.windowDetachCount == 0 && window.firstResponder === x.surface,
              "zoomed=\(zoomed) fills=\(fills) otherWaits=\(otherWaits) back=\(unzoomed) sameSplit=\(sameSplit)")
        // A zoom outlives another pane closing, and ends when the user goes to a tab it hides.
        var keptZoom = false, endedForHiddenTab = false
        if let third = ws.split(vertical: false), let y = third.selected { // x's pane, split down: a third pane
            _ = await prompt(y)
            _ = await shellPID("zoom-third", in: window)
            ws.focus(x)
            ws.toggleZoom()
            ws.close(y, force: true) // a pane the zoom hides goes away
            _ = await wait(3) { ws.groups.count == 2 && TerminalSurfaceView.pendingFrees == 0 }
            keptZoom = ws.zoomedGroup != nil && ws.zoomedGroup === ws.group(of: x) && !a.surface.visible && window.firstResponder === x.surface
            app.store.goToTab(a.id) // as a click on a toast does
            endedForHiddenTab = await wait(3) { ws.zoomedGroup == nil && a.surface.visible && window.firstResponder === a.surface }
            ws.focus(x)
        }
        let zoomText = Self.menuItem("pane.zoom").flatMap { Shortcut(item: $0) }?.display
        check("a zoom outlives another pane closing, ends when a hidden tab is gone to, and its shortcut reads Shift+Cmd+Return",
              keptZoom && endedForHiddenTab && zoomText == "⇧⌘↩", "kept=\(keptZoom) ended=\(endedForHiddenTab) text=\(zoomText ?? "-")")
        let pidAfter = await runInShell("echo $$ > '\(d)/pid-dropped-2.txt'", expecting: "pid-dropped-2.txt", in: window)
        let alone = dropView(of: x)?.canDrop?(x.id, .left) == false && dropView(of: x)?.onDrop?(x.id, .left) == false
        check("the dropped tab keeps its shell and the keyboard; a pane's only tab can't split its own pane",
              pid != nil && pidAfter == pid && window.firstResponder === x.surface && alone && x.surface.windowDetachCount == 0,
              "pid \(pid ?? "-")→\(pidAfter ?? "-") alone=\(alone) detaches=\(x.surface.windowDetachCount)")
        let joined = dropView(of: a)?.onDrop?(x.id, .center) == true && ws.groups.count == 1 && ws.groups[0].tabs.count == 2
        check("dropped in the middle, the tab joins that pane's tabs and its empty pane closes", joined, "groups=\(ws.groups.count)")
        ws.close(x, force: true)
        _ = await wait(3) { ws.groups.flatMap(\.tabs).count == 1 && window.firstResponder === a.surface && TerminalSurfaceView.pendingFrees == 0 }
        type("clear\r", in: window)
    }

    /// Settings › Appearance › Inspector: Over the terminals. They keep their width; the inspector
    /// covers their edge, slides in and out from the window's edge (from where it is, if a slide is
    /// still going), closes on a click in the terminals or Esc typed in it, and gives the keyboard back.
    func runInspectorOver(app: AppDelegate, a: Tab, startedClosed: Bool) async {
        let names = ["The inspector over the terminals: its place at either edge as far as it has slid, the drawer curve, and a settings file from before it (Over) or with a bad value",
                     "With Inspector set to Over the terminals (the default), the window starts with it closed",
                     "Opened over the terminals, the inspector slides in to the window's edge in front of them and behind the toasts; the terminals keep their width and the keyboard",
                     "A click in the terminals closes the inspector over them: it slides out, then is hidden, and the keyboard is in a terminal; so does a click that only moves the keyboard between panes (the terminal's own report of it), and one with the keyboard in its search field; a click on a toast in front of the terminals leaves it open",
                     "The inspector over the terminals goes from where it is when shown and hidden mid-slide, and ends at the edge after a resize mid-slide",
                     "Esc in the inspector over the terminals closes it at once, the keyboard back in the terminal; beside them Esc leaves it",
                     "Back to Beside: the terminals make room again, and a click in them leaves the inspector open"]
        let rules = InspectorOverlay.selfCheck()
        func decoded(_ json: String) -> AppSettings? { try? JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }
        let old = decoded(#"{"appearance": "light", "fontSize": 15}"#), beside = decoded(#"{"inspectorPlacement": "beside"}"#), bad = decoded(#"{"inspectorPlacement": "sideways", "fontSize": 15}"#)
        let filesOK = old?.inspectorPlacement == .over && old?.fontSize == 15 && beside?.inspectorPlacement == .beside && bad?.inspectorPlacement == .over && bad?.fontSize == 15
        check(names[0], rules.isEmpty && filesOK, rules.joined(separator: "; ") + " files: old \(old?.inspectorPlacement.rawValue ?? "nil") beside \(beside?.inspectorPlacement.rawValue ?? "nil") bad \(bad?.inspectorPlacement.rawValue ?? "nil")")
        check(names[1], startedClosed, "placement \(AppSettings().inspectorPlacement)")

        let window = app.window!, content = app.content!, host = app.inspector!
        content.inspectorVisible = false
        app.settingsWindow.apply { $0.inspectorPlacement = .over }
        app.applySettings()
        content.layoutSubtreeIfNeeded()
        let panesClosed = content.paneArea.frame, keyboard = window.firstResponder
        let atEdge = { content.layoutSubtreeIfNeeded(); return abs(host.frame.maxX - content.bounds.maxX) < 0.5 }
        func settled(_ open: Bool) async -> Bool {
            await wait(2, poll: .milliseconds(10)) { content.inspectorVisible == open && content.inspectorSlide == (open ? 1 : 0) && host.isHidden == !open }
        }

        // 3: in, over them.
        content.setInspector(visible: true, animated: true)
        // With Reduce Motion it fades in at the edge instead of moving.
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let moving = await wait(1, poll: .milliseconds(5)) {
            content.layoutSubtreeIfNeeded()
            return content.inspectorSlide > 0 && content.inspectorSlide < 1 && (still ? host.alphaValue > 0 && host.alphaValue < 1 : host.frame.maxX > content.bounds.maxX + 1)
        }
        let inOK = await settled(true)
        let order = content.subviews.firstIndex(of: content.paneArea).map { p in (content.subviews.firstIndex(of: host) ?? -1) > p } == true
            && (content.subviews.firstIndex(of: content.toasts) ?? -1) > (content.subviews.firstIndex(of: host) ?? Int.max)
        let kept = content.paneArea.frame == panesClosed && window.firstResponder === keyboard
        check(names[2], moving && inOK && atEdge() && order && kept && content.inspectorShown && host.frame.width >= WindowContentView.inspectorMinWidth,
              "mid-slide seen=\(moving)\(still ? " (Reduce Motion: a fade)" : "") settled=\(inOK) inspector \(host.frame) of \(content.bounds.width) panes \(content.paneArea.frame) (closed \(panesClosed)) order=\(order) keyboard kept=\(window.firstResponder === keyboard)")

        // 4: a click in the terminals, away from the inspector.
        /// The keyboard in the Tools tab's search field (the inspector open, on that tab).
        func searchField() async -> Bool {
            await wait(2) {
                content.layoutSubtreeIfNeeded()
                func fields(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(fields) }
                return fields(host).first { $0.isEditable }.map { window.makeFirstResponder($0) } == true
            }
        }
        let spot = NSPoint(x: 40, y: content.paneArea.bounds.midY)
        click(at: spot, of: content.paneArea, in: window)
        let closing = await wait(2, poll: .milliseconds(5)) { !content.inspectorVisible }
        let stillDrawn = !host.isHidden && !content.inspectorShown
        let outOK = await settled(false)
        // That click is kept from the terminal (and perhaps from the inspector's monitor) only in an
        // active window, which a background run is not: the terminal's report of it is sent here.
        content.setInspector(visible: true, animated: false)
        TerminalSurfaceView.onFocusClick?(a.surface)
        let focusClick = await settled(false)
        // From the search field: closed, and the keyboard stays in the field until the click has
        // gone where it goes (the next turn), then is in a terminal. A real click here would also
        // move it (the surface's own monitor does), so the close is called as the monitor does.
        let tabBefore = app.front.inspectorTab
        app.front.selectInspectorTab(.tools)
        content.setInspector(visible: true, animated: false)
        let inFieldClick = await searchField()
        content.terminalClicked()
        let heldThroughClick = (window.firstResponder as? NSView)?.isDescendant(of: host) == true
        // In a terminal while the inspector is still sliding out: not handed on by its hiding.
        let fieldKeyboard = await wait(1, poll: .milliseconds(5)) { !host.isHidden && window.firstResponder is TerminalSurfaceView }
        let fieldClosed = await settled(false)
        // A toast keeps its click: on its part left of the inspector, at its narrowest.
        let width = content.inspectorWidth
        content.inspectorWidth = WindowContentView.inspectorMinWidth
        content.setInspector(visible: true, animated: false)
        app.toasts.show(Toast(id: UUID(), tabID: a.id, title: "Self-test", body: "a toast over the terminals"))
        content.layoutSubtreeIfNeeded()
        var toastKept = false, toastNote = "no toast"
        if let f = app.toasts.host.toastFrames.first {
            let at = NSPoint(x: f.minX + 4, y: f.midY)
            let outside = !host.frame.contains(content.convert(at, from: app.toasts.host))
            click(at: at, of: app.toasts.host, in: window)
            let taken = await wait(2) { app.toasts.toasts.isEmpty }
            toastKept = outside && taken && content.inspectorShown
            toastNote = "outside the inspector=\(outside) taken=\(taken) open=\(content.inspectorShown)"
        }
        app.toasts.dismiss(tabID: a.id)
        content.inspectorWidth = width
        content.setInspector(visible: false, animated: false)
        app.front.selectInspectorTab(tabBefore)
        check(names[3], closing && stillDrawn && outOK && window.firstResponder is TerminalSurfaceView && focusClick && inFieldClick && heldThroughClick && fieldClosed && fieldKeyboard && toastKept,
              "closed=\(closing) drawn while sliding out=\(stillDrawn) settled=\(outOK) keyboard=\(window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "none") focus-move click closes=\(focusClick); "
              + "from the search field (in it=\(inFieldClick)): kept there through the click=\(heldThroughClick) closed=\(fieldClosed) keyboard back after=\(fieldKeyboard); toast: \(toastNote)")

        // 5: shown, hidden and shown again mid-slide, then a resize mid-slide. Each step waits until
        // the slide is part way, so a slow machine waits longer instead of missing the middle.
        func partWay() async -> Bool { await wait(1, poll: .milliseconds(2)) { content.inspectorSlide > 0.05 && content.inspectorSlide < 0.95 } }
        content.setInspector(visible: true, animated: true)
        let midIn = await partWay()
        let partIn = content.inspectorSlide
        content.setInspector(visible: false, animated: true)
        let turned = await wait(1, poll: .milliseconds(2)) { content.inspectorSlide < partIn && content.inspectorSlide > 0 }
        content.setInspector(visible: true, animated: true)
        let back = await settled(true)
        content.setInspector(visible: false, animated: false)
        let frame0 = window.frame
        content.setInspector(visible: true, animated: true)
        let midResize = await partWay()
        let atResize = content.inspectorSlide
        window.setFrame(frame0.insetBy(dx: 60, dy: 0), display: true)
        let resized = await settled(true) && atEdge()
        window.setFrame(frame0, display: true)
        let edgeAgain = atEdge()
        check(names[4], midIn && turned && back && midResize && atResize < 1 && resized && edgeAgain,
              "in to \(String(format: "%.2f", partIn)), turned back=\(turned), shown again=\(back), resized at \(String(format: "%.2f", atResize)) and then at the edge=\(resized), and back=\(edgeAgain)")

        // 6: Esc typed in the Tools tab's search field (a key event to its field editor), with the
        // inspector over them, then beside them.
        let tab0 = app.front.inspectorTab
        app.front.selectInspectorTab(.tools)
        /// A real Esc key to the field editor, which takes it as AppKit would from the keyboard.
        func esc() {
            guard let editor = window.firstResponder as? NSView,
                  let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else { return }
            editor.keyDown(with: key)
        }
        let inField = await searchField()
        let sent = window.firstResponder is NSTextView
        esc()
        let atOnce = !content.inspectorVisible && host.isHidden && content.inspectorSlide == 0
        let escKeyboard = window.firstResponder is TerminalSurfaceView
        app.settingsWindow.apply { $0.inspectorPlacement = .beside }
        app.applySettings()
        content.inspectorVisible = true
        let inFieldBeside = await searchField()
        esc()
        let besideStays = content.inspectorVisible && !host.isHidden
        if let tab = window.firstResponder as? NSView, tab.isDescendant(of: host), let surface = app.workspace?.focusedTab?.surface { window.makeFirstResponder(surface) }
        app.front.selectInspectorTab(tab0)
        check(names[5], inField && sent && atOnce && escKeyboard && inFieldBeside && besideStays,
              "over: keyboard in the search field=\(inField) its editor=\(sent) closed at once=\(atOnce) keyboard in a terminal=\(escKeyboard); beside: in the field=\(inFieldBeside) stays=\(besideStays)")

        // 7: beside again.
        content.layoutSubtreeIfNeeded()
        let room = content.paneArea.frame.maxX <= host.frame.minX && content.paneArea.frame.width < panesClosed.width
        click(at: spot, of: content.paneArea, in: window)
        try? await Task.sleep(for: .milliseconds(300))
        check(names[6], room && content.inspectorShown && !content.inspectorOver && host.shadow == nil,
              "panes \(content.paneArea.frame) inspector \(host.frame) shown=\(content.inspectorShown)")
    }

    /// The usage icons (Settings › AI Tools › Plan usage): the inspected tab's plan windows and
    /// per-model limits beside the title bar's buttons and the plan's in the footer, in the style and
    /// colour chosen, the window's last reading kept (dimmed) while a tab without any is in view, the
    /// first thing a narrow title bar drops, and a click opens the Session tab at its usage.
    func runUsageIcons(app: AppDelegate, a: Tab) async {
        let names = ["The usage icons: named and toned as the footer's, a stored reading dimmed after an hour, the window's last reading kept until it resets, the first thing a narrow title bar drops, and a settings file with a bad colour",
                     "Beside the title bar's buttons the tab's 7d and Fable limits, in the footer its 7d window, as bars; Ring and One colour reach both bars",
                     "A tab with no limits in view keeps the window's last reading, dimmed, and a click on the icons opens the Session tab at its usage"]
        let rules = UsageGauges.selfCheck()
        func frames(_ width: CGFloat, usage: CGFloat) -> TitleBarView.Frames {
            TitleBarView.frames(in: NSSize(width: width, height: TitleBarView.height), nameWidth: 70, switcherWidth: 160, searchCompactWidth: 70, usageWidth: usage)
        }
        let wide = frames(1400, usage: 120)
        let placed = wide.usage.map { u in u.maxX + TitleBarView.gap <= (wide.icons.first?.minX ?? 0) + 0.5 && u.minX >= wide.search.maxX + TitleBarView.gap - 0.5 } == true
        // Somewhere the pill keeps its text without the icons and would lose it with them: there they
        // go, and nothing else moves. At no width do they stay while the pill loses its text or the
        // app name goes, with a few icons or many (four model limits).
        let edge = stride(from: 500.0, through: 1600, by: 10).first { w in frames(w, usage: 0).searchShowsText && frames(w, usage: 120) == frames(w, usage: 0) && wide.usage != nil }
        let never = ![120.0, 260, 420].contains { usage in
            stride(from: 300.0, through: 2000, by: 5).contains { w in
                let f = frames(w, usage: usage)
                return f.usage != nil && (!f.searchShowsText || (f.name == nil && frames(w, usage: 0).name != nil))
            }
        }
        let decoded = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"usageStyle": "ring", "usageColor": "red", "fontSize": 15}"#.utf8))
        let fileOK = decoded?.usageStyle == .ring && decoded?.usageColor == nil && decoded?.fontSize == 15 && AppSettings().usageStyle == .bar && AppSettings().usageColor == nil
        check(names[0], rules.isEmpty && placed && edge != nil && never && fileOK,
              rules.joined(separator: "; ") + " placed=\(placed) dropped at \(edge.map { "\(Int($0)) pt" } ?? "no width") never with a pill without text=\(never) file=\(fileOK)")

        let window = app.window!, content = app.content!, bar = content.titleBar
        let inspectorWas = content.inspectorVisible
        app.claudeFolders = [ClaudeSessions.writeFixture(dir.appendingPathComponent("usage-claude", isDirectory: true))]
        app.testSessionPIDs = [getpid()]
        let arrived = await wait(6) { bar.state.gauges.map(\.short) == ["7d", "Fable"] && !bar.state.gauges.contains(where: \.kept) }
        content.layoutSubtreeIfNeeded()
        let inBar = !bar.usageHost.isHidden && bar.usageHost.frame.width > 0 && bar.usageHost.frame.maxX <= bar.sidebarButton.frame.minX - TitleBarView.gap
        let footer = UsageGauges.of(content.statusBar.state.presentation, models: false).map { "\($0.short) \($0.percent)" }
        let tones = bar.state.gauges.map { "\($0.percent) \($0.tone)" }
        note("usage-icons", save(windowImage(window, surfaces: [a.surface]), "usage-icons.png") ? "usage-icons.png" : "failed")
        app.settingsWindow.apply { $0.usageStyle = .ring; $0.usageColor = "#ff8800" }
        app.applySettings()
        let restyled = bar.state.usageStyle == .ring && bar.state.usageColor?.hex == "#ff8800" && content.statusBar.state.usageStyle == .ring && content.statusBar.state.usageColor?.hex == "#ff8800"
        note("usage-icons-ring", save(windowImage(window, surfaces: [a.surface]), "usage-icons-ring.png") ? "usage-icons-ring.png" : "failed")
        app.settingsWindow.apply { $0.usageStyle = .bar; $0.usageColor = nil }
        app.applySettings()
        check(names[1], arrived && inBar && footer == ["7d 98"] && tones == ["98 danger", "40 plain"] && restyled && bar.state.usageStyle == .bar && bar.state.usageColor == nil,
              "title bar \(bar.state.gauges.map { "\($0.short) \($0.percent)%" }) at \(bar.usageHost.frame) shown=\(inBar) tones \(tones) footer \(footer) ring+colour=\(restyled)")

        app.testSessionPIDs = []
        let kept = await wait(6) { bar.state.gauges.map(\.short) == ["7d", "Fable"] && bar.state.gauges.allSatisfy(\.kept) && UsageGauges.of(content.statusBar.state.presentation).isEmpty }
        let dim = bar.state.gauges.allSatisfy { UsageGauges.dimmed($0, now: Date()) }
        if content.inspectorShown { app.toggleInspector(nil) }
        content.layoutSubtreeIfNeeded()
        click(bar.usageHost, in: window)
        let opened = await wait(3) { content.inspectorShown && app.front.inspectorTab == .session }
        app.testSessionPIDs = nil
        app.claudeFolders = []
        if content.inspectorVisible != inspectorWas { app.toggleInspector(nil) }
        check(names[2], kept && dim && opened, "kept=\(kept) dimmed=\(dim) gauges \(bar.state.gauges.map { "\($0.short) kept=\($0.kept)" }) opened Session=\(opened)")
    }

    /// The inspector: the Claude Code session of the focused tab, read from a hand-made Claude
    /// Code folder (the session file names this process). Its tab bar opens Session, Git and Tools
    /// and a click there leaves the keyboard in the terminal; a status bar part opens where it is
    /// explained; a pin keeps it on one tab while the keyboard moves, until that tab closes; ⌥⌘B
    /// hides it. Then the design brief's sample session, marked as a preview, for pictures beside
    /// the owner's (docs/Termspace-Session-UI).
    func runInspector(app: AppDelegate, a: Tab) async {
        let window = app.window!, content = app.content!, host = app.inspector!, ws = app.workspace!
        let model = SessionPresentation.selfCheck()
        app.claudeFolders = [ClaudeSessions.writeFixture(dir.appendingPathComponent("inspector-claude", isDirectory: true))]
        app.testSessionPIDs = [getpid()]
        if !content.inspectorShown { app.toggleInspector(nil) }
        let shown = await wait(5) { host.rootView.state.snapshot?.summary.title == "Fix the bug" }
        // The status bar names the same session as the inspector, from the same state.
        let bar = app.content.statusBar
        let barShows = await wait(3) { bar.plain.contains("Claude · Opus 5.5 high · ultracode · advisor Fable 5.2") && bar.plain.contains("Context —") }
        // The session's workflows: a run that is still going has its agents listed, each with how
        // it ended. No status line reports here, so the plan's weekly window is the one Claude
        // Code cached, in the panel and in the status bar.
        let live = host.rootView.state.presentation
        let flow = live.agents.filter(\.inWorkflow)
            .map { "\($0.name)=\($0.running ? "running" : $0.finished ? "done" : $0.failed ? "failed" : $0.stopped ? "stopped" : "quiet")" }.sorted()
        // The Usage card as Claude's Usage screen draws it: the context's parts from the transcript
        // (no window size without the status line: no free space), the weekly window red at 98 %
        // beside the model's own, and a heads-up (98 % after three of its seven days runs out first).
        let split = live.contextSplit?.parts.map { "\($0.kind.rawValue) \($0.estimated ? "≈" : "")\($0.tokens)\($0.share == nil ? "" : " shared")" }.joined(separator: ", ") ?? "nil"
        let planRows = live.planRows.map { "\($0.group)|\($0.label) \($0.percent) \($0.tone)" }
        let headsUp = live.headsUp(now: host.rootView.state.now)
        check("a workflow's agents are listed while it runs, each with how it ended, and the plan's weekly window shows without the status line step",
              flow == ["audit:files=done", "audit:late=stopped", "bare:one=quiet", "live:one=quiet", "review:bugs=running", "review:perf=failed", "verify:a.swift=done"] && live.limitsCached
                && live.limits.map { "\($0.label) \($0.percent)%" } == ["7d limit 98%"] && bar.plain.contains("7d 98%") && !bar.plain.contains("40%")
                && split == "messages 1952, memory ≈200, skills ≈100, mcp ≈50, system ≈710"
                && planRows == ["Weekly limits|All models 98 danger", "Weekly limits|Fable only 40 plain"]
                && headsUp.count == 1 && headsUp[0].hasPrefix("At this pace you'll run out ") && headsUp[0].hasSuffix("'s reset."),
              "agents=\(flow) limits=\(live.limits.map { "\($0.label) \($0.percent)%" }) cached=\(live.limitsCached) bar=\(bar.plain) split=\(split) plan=\(planRows) headsUp=\(headsUp)")
        app.selectInspectorTab(.git)
        bar.onOpen(.tools, .mcp) // as a click on "MCP" does
        let barOpens = await wait(3) { host.rootView.state.tab == .tools && host.rootView.state.jump?.section == .mcp && !host.rootView.state.on("collapsed.mcp") }
        window.contentView?.layoutSubtreeIfNeeded()
        let beside = content.paneArea.frame.maxX <= host.frame.minX && host.frame.maxX == content.bounds.maxX && !host.isHidden
        // The tab bar: three equal buttons inside its padding; a click changes the tab and nothing else.
        window.makeFirstResponder(a.surface)
        var opened: [InspectorTab] = [], kept = true
        for (i, tab) in [InspectorTab.git, .tools, .session].enumerated() {
            let index = CGFloat(InspectorTab.allCases.firstIndex(of: tab)!)
            let inner = host.bounds.width - 2 * InspectorView.tabBarInset - 8
            let x = InspectorView.tabBarInset + 4 + inner * (index + 0.5) / 3
            let y = InspectorView.tabBarTop + InspectorView.tabBarHeight / 2
            click(at: NSPoint(x: x, y: host.isFlipped ? y : host.bounds.height - y), of: host, in: window)
            if await wait(3, { host.rootView.state.tab == tab }) { opened.append(tab) }
            kept = kept && window.firstResponder === a.surface
            try? await Task.sleep(for: .milliseconds(150)) // drawn before the picture
            note("inspector-\(tab.rawValue)", save(windowImage(window, surfaces: [a.surface]), "inspector-\(tab.rawValue).png") ? "inspector-\(tab.rawValue).png" : "failed")
            _ = i
        }
        // Pinned: the inspector stays on its tab while the keyboard goes to another, until that tab closes.
        var pinned = false, unpinnedOnClose = false
        if let other = ws.addTab() {
            _ = await prompt(other) // a shell that is up, as a tab someone pins
            other.customTitle = "pinned-tab"
            app.testSessionPIDs = [] // no session anywhere while pinned: what shows is the pinned tab's own (none), by its name
            ws.focus(other)
            _ = await wait(3) { app.inspectedTab === other }
            host.rootView.pin()
            ws.focus(a)
            pinned = await wait(3) { host.rootView.state.pinned == "pinned-tab" && host.rootView.state.tabTitle == "pinned-tab" && app.inspectedTab === other }
            try? await Task.sleep(for: .milliseconds(1700)) // a session look or two later, still the pinned tab
            pinned = pinned && host.rootView.state.tabTitle == "pinned-tab" && host.rootView.state.snapshot == nil && window.firstResponder === a.surface
            app.testSessionPIDs = [getpid()]
            ws.close(other, force: true)
            let unpinned = await wait(5) { app.pinnedTabID == nil && host.rootView.state.pinned == nil && host.rootView.state.snapshot?.summary.title == "Fix the bug" }
            let freed = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
            unpinnedOnClose = unpinned && freed
        }
        // In a window too narrow for it, the inspector steps aside and the terminals keep their room.
        let size = window.frame.size
        window.setContentSize(NSSize(width: window.minSize.width, height: content.bounds.height))
        window.contentView?.layoutSubtreeIfNeeded()
        let stepsAside = content.inspectorVisible && host.isHidden && content.inspectorHandle == .zero && content.paneArea.frame.width >= WindowContentView.minPaneWidth
            && content.titleBar.inspectorButton.toolTip?.hasPrefix("Show Inspector") == true
        // Asked for there, it gets the sidebar's room, with one press, whether it was stepped aside or hidden.
        app.toggleInspector(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        var madeRoom = !host.isHidden && !content.sidebarVisible && content.inspectorVisible
        content.sidebarVisible = true
        content.inspectorVisible = false
        window.contentView?.layoutSubtreeIfNeeded()
        app.toggleInspector(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        madeRoom = madeRoom && !host.isHidden && !content.sidebarVisible && content.inspectorVisible
        content.sidebarVisible = true
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
        window.contentView?.layoutSubtreeIfNeeded()

        // Dragging the inspector's inner edge resizes it, for what it shows only. Each drag starts
        // on the middle of the handle where it is now (it moves with every drag), and each wait is
        // for the width the app kept at mouse-up, so the next step acts on a finished drag.
        let widthRules = InspectorWidth.selfCheck()
        let detach0 = a.surface.windowDetachCount
        func dragEdge(_ dxs: [Double], press: Bool = true, release: Bool = true) {
            window.contentView?.layoutSubtreeIfNeeded()
            let handle = content.inspectorHandle
            drag(from: content.convert(NSPoint(x: handle.midX, y: handle.midY), to: nil), by: dxs, in: window, press: press, release: release)
        }
        func doubleClickEdge() {
            window.contentView?.layoutSubtreeIfNeeded()
            let handle = content.inspectorHandle
            click(at: NSPoint(x: handle.midX, y: handle.midY), of: content, in: window, count: 2)
        }
        let w0 = content.inspectorWidth, panes0 = content.paneArea.frame.width
        dragEdge([-30, -60])
        let widened = await wait(3) { abs((app.inspectorWidths["session"] ?? 0) - Double(w0) - 60) < 2 }
        window.contentView?.layoutSubtreeIfNeeded()
        let w1 = content.inspectorWidth, drawn1 = host.frame.width, panes1 = content.paneArea.frame.width
        let followed = abs(w1 - w0 - 60) < 2 && abs(drawn1 - w1) < 1 && abs(panes1 - (panes0 - (w1 - w0))) < 1
        app.selectInspectorTab(.git)
        let gitKept = content.inspectorWidth == CGFloat(InspectorTab.git.width)
        app.selectInspectorTab(.session)
        let sessionKept = content.inspectorWidth == w1
        check("dragging the inspector's edge resizes it, for its tab only, and keeps the terminals and the keyboard",
              widthRules.isEmpty && widened && followed && gitKept && sessionKept && a.surface.windowDetachCount == detach0 && window.firstResponder === a.surface,
              widthRules.joined(separator: "; ") + " width \(Int(w0))→\(Int(w1)) drawn \(Int(drawn1)) terminals \(Int(panes0))→\(Int(panes1)) saved=\(app.inspectorWidths) "
                + "git=\(gitKept) session=\(sessionKept) detaches=\(a.surface.windowDetachCount - detach0) keyboard=\(window.firstResponder === a.surface)")

        // As far as the terminals' minimum, as narrow as the step-aside width, and in the expanded
        // review no narrower than Git (or mouse-up would bring it back wider).
        dragEdge([-5000])
        let toRoom = await wait(3) { (app.inspectorWidths["session"] ?? 0) > Double(w1) + 1 }
        window.contentView?.layoutSubtreeIfNeeded()
        let roomKept = abs(content.paneArea.frame.width - WindowContentView.minPaneWidth) < 1 && !host.isHidden
        let widest = "widest: terminals \(Int(content.paneArea.frame.width)) inspector \(Int(host.frame.width))"
        try? await Task.sleep(for: .milliseconds(150))
        note("inspector-usage-wide", save(windowImage(window, surfaces: [a.surface]), "inspector-usage-wide.png") ? "inspector-usage-wide.png" : "failed")
        dragEdge([5000])
        let toNarrowest = await wait(3) { app.inspectorWidths["session"] == InspectorWidth.narrowest }
        window.contentView?.layoutSubtreeIfNeeded()
        let narrowKept = content.inspectorWidth == CGFloat(InspectorWidth.narrowest) && abs(host.frame.width - content.inspectorWidth) < 1 && !host.isHidden
        let narrowest = "narrowest: \(Int(content.inspectorWidth)) drawn \(Int(host.frame.width)) hidden=\(host.isHidden)"
        // The Usage card at the narrowest Session column.
        try? await Task.sleep(for: .milliseconds(150))
        note("inspector-usage", save(windowImage(window, surfaces: [a.surface]), "inspector-usage.png") ? "inspector-usage.png" : "failed")
        app.selectInspectorTab(.git)
        host.rootView.expandReview()
        let expanded = content.inspectorWidth == CGFloat(InspectorWidth.designWidth(.review))
        // Every width the edge hands the app from here, so a stray one shows (not only the last kept).
        let realResize = content.onInspectorResize
        var resized: [Double?] = []
        content.onInspectorResize = { resized.append($0); realResize?($0) }
        // A plain click keeps nothing, also where the window squeezes the review below what it asks
        // for. Events are handled in order, so the click is done once the drag after it is.
        window.contentView?.layoutSubtreeIfNeeded()
        let squeezed = host.frame.width < content.inspectorWidth
        dragEdge([])
        dragEdge([5000])
        let reviewStops = await wait(3) { app.inspectorWidths["review"] == InspectorTab.git.width } && content.inspectorWidth == CGFloat(InspectorTab.git.width)
        let clickKeepsNothing = resized == [InspectorTab.git.width]
        doubleClickEdge()
        let reviewReset = await wait(3) { app.inspectorWidths["review"] == nil }
        // While the review is still what it shows (a reset after the diff closes would clear Git's),
        // and past the recorder, so `resized` keeps only what the edge handed over.
        if app.inspectorWidths["review"] != nil { realResize?(nil) } // a failed reset must not leave its width for the checks below
        // The diff closes under a drag (a look at Git found its file committed): the drag ends
        // there, and what the pointer does after keeps nothing, for the review or for Git. The
        // double-click after it is a marker: once its reset arrives, the drag's mouse-up was handled.
        dragEdge([40], release: false)
        let pressed = await wait(3) { content.inspectorWidth < CGFloat(InspectorWidth.designWidth(.review)) - 20 }
        host.rootView.selectFile(nil)
        dragEdge([40], press: false)
        doubleClickEdge()
        let marked = await wait(3) { resized.count >= 3 }
        let closedMidDrag = pressed && marked && resized == [InspectorTab.git.width, nil, nil] && content.inspectorWidth == CGFloat(InspectorTab.git.width)
        content.onInspectorResize = realResize
        app.selectInspectorTab(.session)
        check("the inspector's drag stops where the terminals keep their minimum, before it would step aside, and in the expanded review at the Git width",
              toRoom && roomKept && toNarrowest && narrowKept && expanded && squeezed && clickKeepsNothing && reviewStops && reviewReset && closedMidDrag
                && app.inspectorWidths["git"] == nil,
              "\(widest) \(narrowest) expanded=\(expanded) squeezed=\(squeezed) review=\(reviewStops) reset=\(reviewReset) "
                + "closed mid-drag=\(closedMidDrag) (pressed=\(pressed)) handed=\(resized.map { $0.map { "\(Int($0))" } ?? "reset" }) saved=\(app.inspectorWidths)")

        // With the sidebar on the right the inspector is on the left, and so is its handle's side.
        app.moveSidebar(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        let onLeft = host.frame.minX == 0 && content.inspectorHandle.minX == host.frame.maxX
        // Like the sidebar's, the handle takes the first click in a window that is not key.
        let handleMid = content.convert(NSPoint(x: content.inspectorHandle.midX, y: content.inspectorHandle.midY), to: nil)
        let firstMouse = NSEvent.mouseEvent(with: .leftMouseDown, location: handleMid, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1).map { content.acceptsFirstMouse(for: $0) } == true
        dragEdge([60])
        let leftDrag = await wait(3) { abs((app.inspectorWidths["session"] ?? 0) - InspectorWidth.narrowest - 60) < 2 }
        let leftWidth = content.inspectorWidth
        doubleClickEdge()
        let reset = await wait(3) { app.inspectorWidths["session"] == nil && content.inspectorWidth == CGFloat(InspectorTab.session.width) }
        if app.inspectorWidths["session"] != nil { content.onInspectorResize?(nil) } // the checks below expect the design's widths
        // Moved back under a drag of its edge: the drag ends there at the width asked for before it,
        // and the rest of it keeps nothing (it would measure from the other side). The double-click
        // after it is a marker: once its reset arrives, the drag's mouse-up was handled.
        var handed: [Double?] = []
        content.onInspectorResize = { handed.append($0); realResize?($0) }
        dragEdge([40], release: false)
        let pressedLeft = await wait(3) { content.inspectorWidth > CGFloat(InspectorTab.session.width) + 20 }
        app.moveSidebar(nil)
        let movedBack = content.inspectorWidth == CGFloat(InspectorTab.session.width)
        dragEdge([40], press: false)
        doubleClickEdge()
        let markedLeft = await wait(3) { !handed.isEmpty }
        let movedMidDrag = pressedLeft && movedBack && markedLeft && handed == [nil]
        content.onInspectorResize = realResize
        window.contentView?.layoutSubtreeIfNeeded()
        check("with the sidebar on the right the inspector's edge is on its left side, and a double-click gives back the design's width",
              onLeft && firstMouse && leftDrag && reset && movedMidDrag,
              "onLeft=\(onLeft) firstMouse=\(firstMouse) dragged to \(Int(leftWidth)) reset=\(reset) width=\(Int(content.inspectorWidth)) saved=\(app.inspectorWidths) "
                + "moved mid-drag=\(movedMidDrag) (pressed=\(pressedLeft) back=\(movedBack)) handed=\(handed.map { $0.map { "\(Int($0))" } ?? "reset" })")

        let before = content.paneArea.frame.width, inspectorWidth = host.frame.width
        post(11, chars: "∫", unmodified: "b", flags: [.command, .option], in: window) // ⌥⌘B
        let hidden = await wait(3) { !content.inspectorVisible && host.isHidden && content.inspectorHandle == .zero }
        window.contentView?.layoutSubtreeIfNeeded()
        let wider = content.paneArea.frame.width >= before + inspectorWidth - 1
        app.toggleInspector(nil)
        app.testSessionPIDs = nil
        app.claudeFolders = []
        check("the inspector shows the focused tab's Claude Code session beside the terminals; its tabs open with the keyboard left in the terminal; a pin holds until its tab closes; ⌥⌘B hides it",
              model.isEmpty && shown && beside && opened == [.git, .tools, .session] && kept && barShows && barOpens && pinned && unpinnedOnClose
                && stepsAside && madeRoom && hidden && wider && content.inspectorVisible,
              model.joined(separator: "; ") + " shown=\(shown) bar=\(barShows):\(bar.plain) opens=\(barOpens) beside=\(beside) opened=\(opened.map(\.rawValue)) kept=\(kept) "
                + "pinned=\(pinned) unpinned=\(unpinnedOnClose) aside=\(stepsAside) room=\(madeRoom) hidden=\(hidden) wider=\(wider)")

        // A Markdown file beside the terminals (as one Claude Code wrote): opened by a relative
        // name, drawn, every word selectable, read again when it changes, and closed again.
        let render = MarkdownRender.selfCheck()
        let comment = dir.appendingPathComponent("comment.md")
        try? "# Review\n\n- **Looks good**\n- Fix `parse()`\n".write(to: comment, atomically: true, encoding: .utf8)
        // Widths as if dragged (the edge hands them over the same way): Session first, then the file.
        content.onInspectorResize?(450)
        app.openDocument(comment.path)
        let docShown = await wait(3) { host.rootView.state.document?.text?.hasPrefix("# Review") == true && content.inspectorWidth == 640 && !host.isHidden }
        try? await Task.sleep(for: .milliseconds(300))
        note("document", save(windowImage(window, surfaces: [a.surface]), "document.png") ? "document.png" : "failed")
        func findText(_ view: NSView) -> NSTextView? { (view as? NSTextView) ?? view.subviews.lazy.compactMap(findText).first }
        let shownText = findText(host)
        let selectable = shownText?.isSelectable == true && shownText?.isEditable == false && shownText?.string.contains("Looks good") == true
        try? "# Review\n\nSecond pass\n".write(to: comment, atomically: true, encoding: .utf8)
        let reloaded = await wait(5) { host.rootView.state.document?.text?.contains("Second pass") == true }
        // Another file keeps the width a file was given; closing it gives Session's back.
        content.onInspectorResize?(700)
        app.openDocument("no-such-file.md")
        let missing = await wait(3) { host.rootView.state.document?.problem != nil && host.rootView.state.document?.text == nil }
        let docWidth = content.inspectorWidth
        content.onInspectorResize?(nil)
        app.closeDocument()
        let closed = await wait(3) { host.rootView.state.document == nil && content.inspectorWidth == 450 }
        content.onInspectorResize?(nil) // the checks below expect the design's widths
        check("a Markdown file opens beside the terminals, drawn and selectable, is read again when it changes, says when it is missing, and closes",
              render.isEmpty && docShown && selectable && reloaded && missing && docWidth == 700 && closed && app.inspectorWidths.isEmpty,
              render.joined(separator: "; ") + " opened=\(docShown) selectable=\(selectable) reloaded=\(reloaded) missing=\(missing) "
                + "file width=\(Int(docWidth)) closed=\(closed) width=\(Int(content.inspectorWidth)) saved=\(app.inspectorWidths)")

        // The design preview: the brief's sample session in the real inspector and status bar, at
        // about the brief's window size, one picture per reference screen. Labelled "Design preview".
        let visible = window.screen?.visibleFrame.size ?? NSSize(width: 1680, height: 1050)
        window.setContentSize(NSSize(width: min(1680, visible.width), height: min(1050, visible.height - 40)))
        window.contentView?.layoutSubtreeIfNeeded()
        app.testPreview = true
        var previews: [String] = []
        for tab in InspectorTab.allCases {
            app.selectInspectorTab(tab)
            if tab == .git, let file = host.rootView.state.git?.files.first(where: { $0.path.hasSuffix("SessionInspectorView.swift") }) { host.rootView.selectFile(file) }
            app.refreshStatusBar()
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(400))
            let name = "preview-\(tab.rawValue).png"
            if host.rootView.state.preview, save(windowImage(window, surfaces: [a.surface]), name) { previews.append(name) }
            note("preview-\(tab.rawValue)", previews.last == name ? name : "failed")
            if tab == .git { // and side by side, in the expanded review, to compare with the brief's picture
                host.rootView.expandReview()
                host.rootView.toggle("diff.split")
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(400))
                note("preview-git-split", save(windowImage(window, surfaces: [a.surface]), "preview-git-split.png") ? "preview-git-split.png" : "failed")
                host.rootView.toggle("diff.split")
                host.rootView.expandReview()
            }
        }
        let label = host.rootView.state.preview && bar.plain.contains("Context 37%")
        host.rootView.selectFile(nil)
        app.testPreview = false
        app.selectInspectorTab(.session)
        app.refreshStatusBar()
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        let gone = await wait(3) { !host.rootView.state.preview && !bar.plain.contains("Context 37%") }
        check("the design preview shows the brief's sample in all three tabs and the status bar, labelled, and leaves nothing behind",
              previews.count == 3 && label && gone, "pictures=\(previews) label=\(label) gone=\(gone) bar=\(bar.plain)")
    }

    /// A Codex in a tab, through the real lookup (no test processes): a stand-in `sh` holds a
    /// hand-made session file open for writing, as Codex holds its own. The inspector and the status
    /// bar show Codex's own figures, follow the file as it grows, carry nothing of Claude's across a
    /// switch between a Claude Code tab and this one, and let go when the stand-in ends.
    func runCodex(app: AppDelegate, a: Tab) async {
        let window = app.window!, content = app.content!, host = app.inspector!, ws = app.workspace!, bar = content.statusBar
        if !content.inspectorShown { app.toggleInspector(nil) }
        app.testSessionPIDs = nil
        app.selectInspectorTab(.session)
        ws.focus(a)
        window.makeFirstResponder(a.surface)
        let rollout = CodexSessions.writeFixture(dir.appendingPathComponent("codex-home", isDirectory: true))
        // `exec 7>>` opens the file for appending in the shell itself, and `read` keeps it in front.
        type("sh -c 'exec 7>>\"$0\"; read x' '\(rollout.path)'\r", in: window)
        var p: SessionPresentation { host.rootView.state.presentation }
        func codexShown() -> Bool {
            p.provider == .codex && bar.plain.contains("Codex · gpt-6.1-sol xhigh") && bar.plain.contains("7d 88%") && !bar.plain.contains("Claude")
        }
        let found = await wait(5) { codexShown() && bar.plain.contains("Context 4%") && p.title == "Fix parser" && p.codexTokens?.total == 54932 }
        try? await Task.sleep(for: .milliseconds(300)) // drawn before the picture
        note("inspector-codex", save(windowImage(window, surfaces: [a.surface]), "inspector-codex.png") ? "inspector-codex.png" : "failed")
        check("a Codex in a tab is found from the session file its process writes, and the inspector and status bar show Codex's own figures",
              found && p.cost == nil && p.mainTokens == nil && p.recent.count == 3,
              "bar=\(bar.plain) provider=\(p.provider?.rawValue ?? "nil") title=\(p.title) tokens=\(p.codexTokens.map { "\($0.total)" } ?? "nil") steps=\(p.recent.map(\.title))")

        // Codex counts another reply: only the new row is read, and the newest reply fills the context.
        let reply = CodexSessions.fixtureRow(13, "event_msg", #"{"type":"token_count","info":{"total_token_usage":\#(CodexSessions.fixtureTokens(173427, 127168, 1505, 400, 174932)),"last_token_usage":\#(CodexSessions.fixtureTokens(119000, 96000, 1000, 200, 120000)),"model_context_window":475000}}"#)
        if let handle = FileHandle(forWritingAtPath: rollout.path) {
            handle.seekToEndOfFile()
            handle.write(Data((reply + "\n").utf8))
            handle.closeFile()
        }
        let grew = await wait(4) { codexShown() && bar.plain.contains("Context 23%") && p.codexTokens?.total == 174932 }
        check("a Codex session file that grows is followed: the newest reply's context and the new running total",
              grew, "bar=\(bar.plain) tokens=\(p.codexTokens.map { "\($0.total)" } ?? "nil")")

        // A Claude Code tab beside it. This process holds the session file for writing too, so in
        // that tab a Claude Code session and a Codex are both there: Claude Code's is the one, and the
        // Codex is not even looked for. Back in the Codex tab, nothing of Claude's is left.
        var claude = false, unread = false, back = false, clean = false, freed = false, seen = ""
        if let b = ws.addTab() {
            _ = await prompt(b)
            app.claudeFolders = [ClaudeSessions.writeFixture(dir.appendingPathComponent("codex-claude", isDirectory: true))]
            let held = open(rollout.path, O_WRONLY | O_APPEND)
            app.testSessionPIDs = [getpid()]
            ws.selectTab(b)
            claude = await wait(5) { app.inspectedTab === b && p.provider == .claudeCode && bar.plain.contains("Claude · Opus 5.5") && bar.plain.contains("7d 98%") }
            unread = app.sessions.codex == nil
            if held >= 0 { close(held) }
            app.testSessionPIDs = nil
            ws.selectTab(a) // the same pane: its tab is chosen, as a click on it does
            back = await wait(5) { app.inspectedTab === a && codexShown() && bar.plain.contains("Context 23%") }
            seen = "inspected=\(app.inspectedTab === a) key=\(app.sessions.key == a.id) codex=\(app.sessions.codex != nil) claudeFound=\(app.sessions.snapshot != nil) "
                + "provider=\(p.provider?.rawValue ?? "nil") pids=\(a.surface.foregroundProcesses) then=\(bar.plain)"
            clean = p.cost == nil && p.mainTokens == nil && p.allTokens == nil && p.agents.isEmpty && p.skills.isEmpty && p.servers.isEmpty
                && p.limits.map { "\($0.label) \($0.percent)" } == ["7d limit 88"] && !bar.plain.contains("7d 98%") && !bar.plain.contains("advisor") && !bar.plain.contains("ultracode")
            ws.close(b, force: true)
            freed = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
            app.claudeFolders = []
        }
        check("between a Claude Code tab and a Codex tab each shows only its own figures; where both run, Claude Code's session is the one",
              claude && unread && back && clean && freed, "claude=\(claude) codexUnread=\(unread) back=\(back) clean=\(clean) freed=\(freed) \(seen) now=\(bar.plain)")

        // Return ends the stand-in: no Codex in front of the tab, so a plain terminal again.
        type("\r", in: window)
        let ended = await wait(5) { p.provider == nil && !bar.plain.contains("Codex") && app.sessions.codex == nil }
        check("when the Codex ends, the tab is a plain terminal again", ended, "bar=\(bar.plain) provider=\(p.provider?.rawValue ?? "nil")")
    }

    /// Telemetry from a remote machine: the Termspace plugin there sends its status as a window title
    /// (`ClaudeStatus.frame(title:)`). The bytes are the same whether they come over ssh or not, so
    /// the local tab `a` prints them: no host is ever reached. `read x` and `head` hold each command
    /// open, so what is checked happens before the command ends, not because it ended.
    func runRemoteStatus(app: AppDelegate, a: Tab) async {
        let window = app.window!, content = app.content!, host = app.inspector!, ws = app.workspace!, bar = content.statusBar
        if !content.inspectorShown { app.toggleInspector(nil) }
        // Rule 1: a transcript found in front of the tab would outrank a frame, so only the tab's real
        // processes are looked at (a shell and `read` run no Claude Code).
        app.testSessionPIDs = nil
        app.selectInspectorTab(.session)
        ws.focus(a)
        window.makeFirstResponder(a.surface)
        var p: SessionPresentation { host.rootView.state.presentation }
        let statusFile = app.statusFolder.url.appendingPathComponent("\(a.id.uuidString).json")
        var asTitle = false
        func notTitle() { if a.title.hasPrefix("termspace;") { asTitle = true } }

        // A frame reaches the inspector and the status bar, for its own tab only, and goes with its command.
        type(#"printf '\e]2;termspace;1;m=Opus&c=42&w=98,1900000000\a'; read x"# + "\r", in: window)
        let shown = await wait(4) {
            notTitle()
            return a.remoteStatus?.model == "Opus" && bar.plain.contains("Claude · Opus") && bar.plain.contains("Context 42%") && bar.plain.contains("7d 98%")
                && p.source?.label == "Claude Code on remote host (forwarded)" && p.updated != nil && !p.shows(.steps)
                && bar.plain.contains("remote host") && p.remote && p.folder == nil
        }
        try? await Task.sleep(for: .milliseconds(1700)) // the app looks for a session in front of the tab every 1.5 s
        notTitle()
        let onlyFrame = app.statusFolder.statuses[a.id] == nil && !FileManager.default.fileExists(atPath: statusFile.path) && app.sessions.key == a.id && app.sessions.snapshot == nil
        var leak = "no second tab"
        if let b = ws.addTab() {
            _ = await prompt(b)
            let clean = await wait(3) { app.inspectedTab === b && p.provider == nil && !bar.plain.contains("Claude") }
            leak = clean && b.remoteStatus == nil ? "" : "b: provider=\(p.provider?.rawValue ?? "nil") bar=\(bar.plain)"
            ws.selectTab(a)
            ws.close(b, force: true)
            _ = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
        }
        let back = await wait(3) { app.inspectedTab === a && bar.plain.contains("Context 42%") }
        type("\r", in: window)
        let ended = await wait(5) { a.remoteStatus == nil && p.provider == nil && !bar.plain.contains("Claude") && !p.remote }
        check("a status frame from the plugin on a remote machine shows for its tab only, labelled as forwarded, never as a title or a file, and goes when its command ends",
              shown && onlyFrame && !asTitle && leak.isEmpty && back && ended,
              "shown=\(shown) onlyFrame=\(onlyFrame) asTitle=\(asTitle) leak=\(leak) back=\(back) ended=\(ended) bar=\(bar.plain) source=\(p.source?.label ?? "nil") title=\(a.title)")

        // The plugin's end frame clears it while the command still runs (`head` is in front, not the shell).
        let atPrompt = a.surface.foregroundProcesses
        type(#"printf '\e]2;termspace;1;c=10\a'; head -n 1 >/dev/null; printf '\e]2;termspace;1;end\a'; head -n 1 >/dev/null"# + "\r", in: window)
        let set = await wait(4) { a.remoteStatus == ClaudeStatus(contextUsedPercent: 10) && bar.plain.contains("Context 10%") }
        type("\r", in: window)
        let cleared = await wait(4) { a.remoteStatus == nil && p.provider == nil }
        let running = a.surface.foregroundProcesses != atPrompt
        type("\r", in: window)
        _ = await wait(4) { a.surface.foregroundProcesses == atPrompt }
        // Each way a command can be over clears it on its own: a prompt, a command's end, the shell's exit
        // (the events alone, as in runChrome; `a`'s folder is reported as it is).
        let ends: [(String, TerminalEvent)] = [("prompt", .pwd(a.directory ?? NSHomeDirectory())), ("commandEnd", .commandFinished), ("exit", .childExited(exitCode: 0))]
        // Before each: the same frame again is news again (its time is when it last arrived), and a
        // frame of another version changes nothing, the title included.
        let endsClear = ends.map { name, event -> String in
            a.surface.onEvent?(.title("termspace;1;c=5"))
            a.remoteStatusAt = .distantPast
            a.surface.onEvent?(.title("termspace;1;c=5"))
            let title = a.title
            a.surface.onEvent?(.title("termspace;2;c=9"))
            let had = a.remoteStatus == ClaudeStatus(contextUsedPercent: 5) && (a.remoteStatusAt ?? .distantPast) > .distantPast && a.title == title
            a.surface.onEvent?(event)
            return had && a.remoteStatus == nil && a.remoteStatusAt == nil ? "" : name
        }.joined()
        check("the plugin's end frame clears a remote status before its command ends, and so do a prompt, a command's end and the shell's exit",
              set && cleared && running && endsClear.isEmpty,
              "set=\(set) cleared=\(cleared) running=\(running) front=\(a.surface.foregroundProcesses) atPrompt=\(atPrompt) notCleared=\(endsClear)")

        // A local status document outranks a frame (rule 4): any program can print a frame. Nothing of the frame is merged in.
        try? Data(#"{"model":{"display_name":"Local"}}"#.utf8).write(to: statusFile)
        app.statusFolder.reload()
        type(#"printf '\e]2;termspace;1;m=Remote&c=50\a'; read x"# + "\r", in: window)
        let both = await wait(4) { a.remoteStatus?.model == "Remote" && app.statusFolder.statuses[a.id]?.model == "Local" && bar.plain.contains("Claude · Local") }
        let localWins = both && p.model == "Local" && p.source?.label == "Claude Code's status line" && p.forwardedFrom == nil && p.contextPercent == nil && !bar.plain.contains("Remote")
        type("\r", in: window)
        let bothGone = await wait(5) { a.remoteStatus == nil && app.statusFolder.statuses[a.id] == nil && !FileManager.default.fileExists(atPath: statusFile.path) }
        check("a local status document outranks a remote frame, with nothing of the frame merged in", localWins && bothGone,
              "both=\(both) model=\(p.model ?? "nil") source=\(p.source?.label ?? "nil") context=\(p.contextPercent.map { "\($0)" } ?? "nil") bar=\(bar.plain) gone=\(bothGone)")

        // A frame too long for Ghostty (256 bytes or more) is dropped whole: the one before it stands.
        asTitle = false
        type(#"printf '\e]2;termspace;1;c=7\a'; printf '\e]2;termspace;1;m=%0300d\a' 0; printf '\e]2;after-big\a'; read x"# + "\r", in: window)
        let after = await wait(4) { notTitle(); return a.title == "after-big" }
        let kept = a.remoteStatus == ClaudeStatus(contextUsedPercent: 7)
        type("\r", in: window)
        let afterGone = await wait(5) { a.remoteStatus == nil }
        check("an oversized frame is dropped whole: the status before it stands, and it is never a title", after && kept && !asTitle && afterGone,
              "after=\(after) status=\(String(describing: a.remoteStatus)) asTitle=\(asTitle) title=\(a.title)")

        // A notification (OSC 777) beside a frame still reaches its tab. The window is reported out of
        // sight (as in runChrome) so the tab in front is not being looked at; the notice comes a second
        // later, by when that is set (Ghostty also lets through one notification a second, app-wide).
        let body = "done-\(Int.random(in: 1000...9999))"
        type(#"printf '\e]2;termspace;1;m=Opus\a'; sleep 1; printf '\e]777;notify;Build;"# + body + #"\a'; read x"# + "\r", in: window)
        let framed = await wait(3) { a.remoteStatus?.model == "Opus" }
        let realInSight = WorkspaceController.windowInSight
        TerminalSurfaceView.ignoreWindowOcclusion = false
        WorkspaceController.windowInSight = { _ in false }
        let toast = await wait(5) { app.toasts.toasts.contains { $0.tabID == a.id && $0.title == "Build" && $0.body == body } }
        let unchanged = a.remoteStatus == ClaudeStatus(model: "Opus") && a.attention == .notification
        TerminalSurfaceView.ignoreWindowOcclusion = true
        WorkspaceController.windowInSight = realInSight
        app.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        let seen = await wait(3) { a.attention == .none && !app.toasts.toasts.contains { $0.tabID == a.id } }
        type("\r", in: window)
        let noticeGone = await wait(5) { a.remoteStatus == nil && p.provider == nil }
        check("a notification beside a frame still reaches its tab, and leaves the frame's status as it was",
              framed && toast && unchanged && seen && noticeGone && window.firstResponder === a.surface,
              "framed=\(framed) toast=\(toast) toasts=\(app.toasts.toasts.map(\.title)) status=\(String(describing: a.remoteStatus)) attention=\(a.attention) seen=\(seen) gone=\(noticeGone)")
    }

    /// Claude Code's OpenTelemetry counters (Telemetry.swift): the pure rules, then the real receiver,
    /// switched on and off through Settings as its window does, and posted to with curl from a tab
    /// opened while it is on, as Claude Code would. No Claude Code is started.
    func runTelemetry(app: AppDelegate, a: Tab) async {
        let window = app.window!, content = app.content!, host = app.inspector!, ws = app.workspace!, d = dir.path
        let pure = TelemetryUsage.selfCheck(in: dir)
        check("telemetry: OTLP points, delta-only usage with retries counted once, the request rules and the variables for new tabs", pure.isEmpty, pure.prefix(6).joined(separator: " | "))

        if !content.inspectorShown { app.toggleInspector(nil) }
        app.selectInspectorTab(.session)
        app.claudeFolders = [ClaudeSessions.writeFixture(dir.appendingPathComponent("telemetry-claude", isDirectory: true))]
        app.testSessionPIDs = [getpid()]
        ws.focus(a)
        window.makeFirstResponder(a.surface)
        var p: SessionPresentation { host.rootView.state.presentation }
        let fixture = await wait(5) { host.rootView.state.snapshot?.ref.sessionID == ClaudeSessions.fixtureSession && p.mainTokens != nil }
        let transcript = p.mainTokens
        let offBefore = p.telemetryState == nil && p.telemetryHeadline(now: Date()) == nil && p.telemetryNote == nil

        // On, as the Settings window's switch does. The port answers on loopback only.
        app.settingsWindow.apply { $0.claudeTelemetry = true }
        app.applySettings()
        let port = app.telemetry?.port ?? 0, token = app.telemetry?.token ?? ""
        let loopback = Self.connects(to: "127.0.0.1", port: port)
        let lan = Self.firstLANAddress()
        let fromLAN = lan.map { Self.connects(to: $0, port: port) }
        // `applySettings` runs for every edit: an unrelated one keeps the same receiver.
        app.settingsWindow.apply { $0.ligatures.toggle() }
        app.applySettings()
        let kept = app.telemetry?.port == port && app.telemetry?.token == token && !token.isEmpty
        app.settingsWindow.apply { $0.ligatures.toggle() }
        app.applySettings()
        // The generic endpoint and a logs exporter are never set: either would run into the metrics endpoint.
        let echo = "echo \"$CLAUDE_CODE_ENABLE_TELEMETRY $OTEL_METRICS_EXPORTER $OTEL_EXPORTER_OTLP_METRICS_ENDPOINT$OTEL_EXPORTER_OTLP_ENDPOINT$OTEL_LOGS_EXPORTER\""
        let before = await runInShell(echo + " > '\(d)/otel-a.txt'", expecting: "otel-a.txt", in: window)
        var newTab: String?, posted = "no tab", second: String?, wrong: String?, plain: String?, large: String?, apart: String?, shown = false, again = false, transcriptKept = false
        var headline = "nil", total = "nil"
        if let b = ws.addTab() {
            _ = await prompt(b)
            ws.focus(b)
            window.makeFirstResponder(b.surface)
            newTab = await runInShell(echo + " > '\(d)/otel-b.txt'", expecting: "otel-b.txt", in: window)
            // The first captured run, for the inspector fixture's session.
            let body = dir.appendingPathComponent("otlp.json")
            try? TelemetryUsage.sampleExport(session: ClaudeSessions.fixtureSession).write(to: body)
            // Another session's export, and nothing (for the oversized header).
            let other = dir.appendingPathComponent("otlp-other.json"), empty = dir.appendingPathComponent("otlp-empty.json")
            try? TelemetryUsage.export([(TelemetryPoint.Metric.tokens.rawValue, ["session.id": "another-session", "query_source": "main", "type": "input"], 1000)]).write(to: other)
            try? Data().write(to: empty)
            func curl(_ auth: String, _ type: String, _ file: String, _ extra: String = "", data: URL? = nil) async -> String? {
                await runInShell("/usr/bin/curl -s -o /dev/null -w '%{http_code}' -H 'Expect:' -H \(auth) -H 'Content-Type: \(type)' \(extra)--data-binary @'\((data ?? body).path)' "
                                 // Written aside and moved in whole: the file exists before curl has answered.
                                 + "\"$OTEL_EXPORTER_OTLP_METRICS_ENDPOINT\" > '\(d)/\(file).part'; mv '\(d)/\(file).part' '\(d)/\(file)'", expecting: file, in: window)
            }
            let bearer = "\"${OTEL_EXPORTER_OTLP_METRICS_HEADERS/=/: }\""
            posted = await curl(bearer, "application/json", "otel-post-1.txt") ?? "no file"
            shown = await wait(3) { p.telemetry?.total.total == 38542 && p.telemetryHeadline(now: Date())?.hasPrefix("Telemetry since ") == true }
            headline = p.telemetryHeadline(now: Date()) ?? "nil"
            transcriptKept = p.mainTokens == transcript && p.sourceText == "session transcript · telemetry"
            // The same export again (as an exporter's retry), a wrong token and the wrong type: nothing more counted.
            second = await curl(bearer, "application/json", "otel-post-2.txt")
            wrong = await curl("'Authorization: Bearer wrong'", "application/json", "otel-post-3.txt")
            plain = await curl(bearer, "text/plain", "otel-post-4.txt")
            // A 20 KB header, complete in one read: refused. Another session's export: kept apart from this one.
            large = await curl(bearer, "application/json", "otel-post-5.txt", "-H \"X-Pad: $(head -c 20000 /dev/zero | tr '\\0' a)\" ", data: empty)
            apart = await curl(bearer, "application/json", "otel-post-6.txt", data: other)
            try? await Task.sleep(for: .milliseconds(1200)) // past the receiver's half-second publishing
            again = p.telemetry?.total.total == 38542
            total = p.telemetry.map { "\($0.total.total)" } ?? "nil"
            ws.focus(a)
            ws.close(b, force: true)
            _ = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
        }
        let want = "1 otlp http://127.0.0.1:\(port)/v1/metrics"
        check("telemetry switched on in Settings listens on loopback only, keeps its port through other edits, and reaches new tabs only",
              fixture && offBefore && port != 0 && loopback && fromLAN != true && kept && before == "" && newTab == want,
              "port=\(port) loopback=\(loopback) lan=\(lan ?? "no non-loopback IPv4 address, not tried") fromLAN=\(fromLAN.map { "\($0)" } ?? "-") kept=\(kept) "
                + "oldTab=\(before.map { "\"\($0)\"" } ?? "no file") newTab=\(newTab ?? "no file") fixture=\(fixture) offBefore=\(offBefore)")
        check("a post from that tab with its token shows Claude Code's counter beside the transcript's figures; a retry, a wrong token, the wrong type, an oversized header and another session add nothing",
              posted == "200" && shown && transcriptKept && second == "200" && wrong == "401" && plain == "415" && large == "431" && apart == "200" && again,
              "posted=\(posted) shown=\(shown) headline=\(headline) transcriptKept=\(transcriptKept) source=\(p.sourceText ?? "nil") second=\(second ?? "nil") wrong=\(wrong ?? "nil") plain=\(plain ?? "nil") large=\(large ?? "nil") apart=\(apart ?? "nil") total=\(total)")

        // Telemetry set up elsewhere after the receiver started: a new tab, and a new workspace's
        // first, get nothing, while the receiver keeps its port, token and figures for the tabs
        // already reporting. Set up there no more: the session timer notices, and new tabs get the
        // variables again.
        let home = dir.appendingPathComponent("telemetry-home", isDirectory: true)
        let elsewhere = home.appendingPathComponent(".claude/settings.json")
        try? FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(#"{"env": {"OTEL_EXPORTER_OTLP_ENDPOINT": "http://collector.example:4318"}}"#.utf8).write(to: elsewhere)
        app.telemetrySettingsRoot = (home, dir.appendingPathComponent("telemetry-managed", isDirectory: true))
        let receiving = (port: app.telemetry?.port, token: app.telemetry?.token)
        var elsewhereTab: String?, leftAlone = false, freshWorkspace = false, recovered = false, sameReceiver = false, againTab: String?
        if let c = ws.addTab() {
            _ = await prompt(c)
            ws.focus(c)
            window.makeFirstResponder(c.surface)
            elsewhereTab = await runInShell(echo + " > '\(d)/otel-e.txt'", expecting: "otel-e.txt", in: window)
            leftAlone = await wait(3) { p.telemetryState?.availability == .disabled && p.telemetryState?.place?.hasSuffix("/.claude/settings.json") == true }
            ws.focus(a)
            ws.close(c, force: true)
            _ = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
        }
        try? FileManager.default.removeItem(at: elsewhere)
        recovered = await wait(5) { p.telemetryState?.availability == .available && p.telemetry?.total.total == 38542 }
        sameReceiver = receiving.port != nil && app.telemetry?.port == receiving.port && app.telemetry?.token == receiving.token
        // Set up there again and a new workspace at once (no tab or timer tick between): its first
        // terminal, made while the workspace is, gets nothing either.
        try? Data(#"{"env": {"OTEL_EXPORTER_OTLP_ENDPOINT": "http://collector.example:4318"}}"#.utf8).write(to: elsewhere)
        if let fresh = app.store?.add() {
            freshWorkspace = fresh.environment["CLAUDE_CODE_ENABLE_TELEMETRY"] == nil && fresh.environment["OTEL_METRICS_EXPORTER"] == nil
            if let tab = fresh.focusedTab { _ = await prompt(tab) }
            app.store?.close(fresh, force: true)
            _ = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
        }
        try? FileManager.default.removeItem(at: elsewhere)
        _ = await wait(5) { p.telemetryState?.availability == .available }
        if let e = ws.addTab() {
            _ = await prompt(e)
            ws.focus(e)
            window.makeFirstResponder(e.surface)
            againTab = await runInShell(echo + " > '\(d)/otel-f.txt'", expecting: "otel-f.txt", in: window)
            ws.focus(a)
            ws.close(e, force: true)
            _ = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
        }
        app.telemetrySettingsRoot = nil
        check("telemetry set up elsewhere while the receiver runs: new tabs and a new workspace's first get nothing, the receiver keeps its port, token and figures; removed, new tabs get the variables again",
              elsewhereTab == "" && leftAlone && freshWorkspace && recovered && sameReceiver && againTab == want,
              "newTab=\(elsewhereTab.map { "\"\($0)\"" } ?? "no file") leftAlone=\(leftAlone) freshWorkspace=\(freshWorkspace) recovered=\(recovered) sameReceiver=\(sameReceiver) "
                + "again=\(againTab ?? "no file") state=\(String(describing: p.telemetryState)) total=\(p.telemetry.map { "\($0.total.total)" } ?? "nil")")

        // Off: the port stays this app's (terminals already open still send there) and refuses even
        // a post with the token, new tabs get nothing, and the inspector shows no telemetry.
        let openPort = app.telemetry?.port ?? port, openToken = app.telemetry?.token ?? token
        app.settingsWindow.apply { $0.claudeTelemetry = false }
        app.applySettings()
        var after: String?, refused: String?
        if let c = ws.addTab() {
            _ = await prompt(c)
            ws.focus(c)
            window.makeFirstResponder(c.surface)
            after = await runInShell(echo + " > '\(d)/otel-c.txt'", expecting: "otel-c.txt", in: window)
            try? TelemetryUsage.sampleExport(session: ClaudeSessions.fixtureSession).write(to: dir.appendingPathComponent("otlp-off.json"))
            refused = await runInShell("/usr/bin/curl -s -m 3 -o /dev/null -w '%{http_code}' -H 'Expect:' -H 'Authorization: Bearer \(openToken)' -H 'Content-Type: application/json' "
                                       + "--data-binary @'\(dir.appendingPathComponent("otlp-off.json").path)' http://127.0.0.1:\(openPort)/v1/metrics > '\(d)/otel-off.part'; mv '\(d)/otel-off.part' '\(d)/otel-off.txt'",
                                       expecting: "otel-off.txt", in: window)
            ws.focus(a)
            ws.close(c, force: true)
            _ = await wait(4) { TerminalSurfaceView.pendingFrees == 0 && window.firstResponder === a.surface }
        }
        // Seconds after the switch, long past an asynchronous cancel.
        let held = !Self.binds(port: openPort)
        let gone = await wait(3) { p.telemetryState == nil && p.telemetry == nil && p.sourceText == "session transcript" }
        check("telemetry switched off keeps its port and refuses a post with the token, new tabs get no variables, and the inspector shows no telemetry",
              openPort != 0 && held && refused == "000" && after == "" && gone && app.telemetry == nil && !app.settings.claudeTelemetry,
              "held=\(held) refused=\(refused ?? "no file") newTab=\(after.map { "\"\($0)\"" } ?? "no file") gone=\(gone) state=\(String(describing: p.telemetryState))")
        // As runRemoteStatus left it.
        app.claudeFolders = []
        app.testSessionPIDs = nil
    }

    /// A TCP connect to `ip`:`port` (a refused one returns at once; at most a second otherwise).
    static func connects(to ip: String, port: UInt16) -> Bool {
        guard port != 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var limit = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return false }
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }

    /// Whether another program could bind 127.0.0.1 at `port` now: false while a listener holds it.
    /// With SO_REUSEADDR, as such a program would, so the port's closed connections waiting out
    /// TIME_WAIT do not count as held.
    static func binds(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }

    /// This Mac's first IPv4 address that is not loopback, nil when it has none (no network).
    static func firstLANAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let item = next?.pointee {
            next = item.ifa_next
            guard let address = item.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET), item.ifa_flags & UInt32(IFF_UP) != 0, item.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var inet = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard inet_ntop(AF_INET, &inet, &text, socklen_t(text.count)) != nil else { continue }
            return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }

    /// New Task and Remove Task (NewTask.swift, design `_plan/designs/new-task-worktree.md`) on a
    /// real repository in the test folder, with hooks that would leave a file if git ran them.
    /// Ends as it began: the workspace that was on screen, and no task workspace left.
    func runNewTask(app: AppDelegate) async {
        let pure = NewTask.selfCheck()
        check("New Task's own rules hold: names, branches, folders, the parsers, and argv with no force and no network", pure.isEmpty, pure.joined(separator: "; "))
        let names = ["New Task creates the branch and the worktree from the base, starts the workspace's shell there, leaves claude typed and not run, leaves the main checkout's uncommitted change alone, and runs no hook",
                     "New Task refuses a bad name, an existing branch and an existing folder in words that fit the sheet, Create stays off, and nothing is made",
                     "A worktree's workspace names its repository in the sidebar and the Git panel and offers Remove Task; a main checkout does neither; a task saves as a plain workspace",
                     "Remove Task with uncommitted files removes nothing and says why; after a commit of its own the folder goes, the workspace closes, the branch stays and git branch -D is named, not run",
                     "Remove Task is off while something runs, then removes a clean task's folder, its ignored files and its branch, and a window's last workspace is replaced, never closing the window",
                     "Remove Task on a detached worktree: clean, nothing is lost and no branch is named; after a commit there, that commit is lost with the folder",
                     "Remove Task on a branch whose upstream was deleted after a push: merged into main or not, as git branch -d then decides, and never unchecked",
                     "Remove Task sees populated submodules, which git worktree remove refuses, and not an unpopulated one, which it removes",
                     "New Task and Remove Task refuse a repository under ~/.claude*, ~/.codex*, CLAUDE_CONFIG_DIR or CODEX_HOME, and nothing else",
                     "The New Task sheet grows while a name is typed in it, and the Task name field keeps its edit, its caret and the next key",
                     "The New Task sheet keeps its fields where they are and its size while up to three problem lines come and go"]
        guard let git = GitChanges.executable, let w = app.front, let window = app.window else { names.forEach { check($0, false, "no git or no window") }; return }
        let store = w.store!, start = store.current, fm = FileManager.default
        let root = dir.appendingPathComponent("new-task", isDirectory: true).path, repo = root + "/repo", hooksRan = root + "/hook-ran"
        let script = "set -e; export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; mkdir -p '\(repo)'; cd '\(repo)'; g='\(git)'; $g init -q -b main; "
            + "printf 'one\\n' > a.txt; printf 'build/\\n' > .gitignore; $g add a.txt .gitignore; $g -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m 'First commit'; "
            + "printf 'changed\\n' > a.txt; mkdir -p .git/hooks; for h in post-checkout reference-transaction; do printf '#!/bin/sh\\ntouch \"%s-'$h'\"\\n' '\(hooksRan)' > .git/hooks/$h; chmod +x .git/hooks/$h; done"
        let (made, _) = await Self.run("/bin/sh", ["-c", script])
        // The repository's real path: git reports it so (the test folder may be reached through a link).
        // realpath, not URL's resolvingSymlinksInPath, which turns /private/var back into /var.
        func realPath(_ p: String) -> String { realpath(p, nil).map { defer { free($0) }; return String(cString: $0) } ?? p }
        let main = realPath(repo), wt = main + "-wt"
        func sh(_ line: String, in folder: String) async -> (Int32, String) {
            await Self.run("/bin/sh", ["-c", "export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; cd '\(folder)' && \(line)"])
        }
        func ref(_ b: String) async -> Bool { await sh("'\(git)' rev-parse -q --verify refs/heads/\(b)", in: main).0 == 0 }
        func refCount() async -> String { await sh("'\(git)' for-each-ref refs/heads | wc -l", in: main).1.trimmingCharacters(in: .whitespacesAndNewlines) }
        func hooks() -> Bool { ((try? fm.contentsOfDirectory(atPath: root)) ?? []).contains { $0.hasPrefix("hook-ran") } }
        func openSheet() async -> NewTaskSheet? {
            app.newTask(at: main, in: w)
            guard await wait(5, { app.newTaskSheet != nil && window.attachedSheet != nil }) else { return nil }
            return app.newTaskSheet
        }
        func edit(_ sheet: NewTaskSheet, _ field: NSTextField, _ text: String) {
            field.stringValue = text
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        func answer(_ alert: NSAlert, _ button: Int) async -> Bool {
            alert.buttons[button].performClick(nil)
            return await wait(3) { !alert.window.isVisible }
        }
        /// What a person sees after the next layout pass: the fields, the red lines and Copy Exact
        /// Commands inside the sheet window, clear of its buttons and of its title and notes (a sheet
        /// that did not grow pushed its fields up over the notes). The accessory's height alone says
        /// nothing: a layout pass sizes it to its content.
        func onSheet(_ sheet: NewTaskSheet) -> (ok: Bool, detail: String) {
            guard let content = sheet.alert.window.contentView else { return (false, "no content view") }
            sheet.alert.window.layoutIfNeeded()
            func texts(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(texts) }
            let rect = { (v: NSView) in content.convert(v.bounds, from: v) }
            guard let accessory = sheet.alert.accessoryView else { return (false, "no accessory") }
            let shown = [accessory, sheet.problems, sheet.copyExact].map(rect), buttons = sheet.alert.buttons.map(rect)
            let notes = texts(content).filter { [sheet.alert.messageText, sheet.alert.informativeText].contains($0.stringValue) }.map(rect)
            // Both notes found (title and notes), else nothing is checked against them; the red line keeps its width.
            let ok = notes.count == 2 && shown[1].width >= 500 && shown.allSatisfy { r in content.bounds.contains(r) && !(buttons + notes).contains { $0.intersects(r) } }
            return (ok, "content=\(content.bounds.size) fields=\(shown[0]) problems=\(shown[1]) copy=\(shown[2]) buttons=\(buttons) notes=\(notes)")
        }

        // 2: a task made through the sheet, with claude chosen.
        let args = dir.appendingPathComponent("claude-args.txt"), real = dir.appendingPathComponent("real-ai-ran.txt")
        let before = (try? Data(contentsOf: args), try? Data(contentsOf: real))
        var t1: WorkspaceController?
        if made == 0, let sheet = await openSheet() {
            edit(sheet, sheet.name, "t1")
            sheet.agent.selectItem(withTitle: "claude")
            let shown = sheet.commands.stringValue, cmd = sheet.command
            note("new-task-sheet", save(windowImage(sheet.alert.window, surfaces: []), "new-task-sheet.png") ? "new-task-sheet.png" : "failed")
            let enabled = sheet.alert.buttons[0].isEnabled
            _ = await answer(sheet.alert, 0)
            let folder = wt + "/t1"
            if await wait(10, { store.current.workingDirectory == folder }) { t1 = store.current }
            let tab = t1?.focusedTab
            let want = NewTask.word(AIResume.claude)
            let squeezed = { (text: String) in text.filter { !$0.isWhitespace } }
            let typed = await wait(8) { tab.map { squeezed($0.surface.visibleText()).contains(squeezed(want)) } ?? false }
            let there = await wait(5) { tab?.directory.map(realPath) == folder }
            try? await Task.sleep(for: .milliseconds(600))
            let ran = (try? Data(contentsOf: args)) != before.0 || (try? Data(contentsOf: real)) != before.1
            let file = try? String(contentsOfFile: folder + "/a.txt", encoding: .utf8), mainFile = try? String(contentsOfFile: main + "/a.txt", encoding: .utf8)
            let sameCommit = await sh("test \"$('\(git)' rev-parse refs/heads/t1)\" = \"$('\(git)' rev-parse refs/heads/main)\"", in: main).0 == 0
            check(names[0], enabled && t1?.name == "t1" && sameCommit && file == "one\n" && mainFile == "changed\n" && !hooks() && typed && there && !ran
                    && shown.contains(NewTask.display(cmd)) && cmd.arguments == ["worktree", "add", "--no-track", "-b", "t1", "--", folder, "refs/heads/main"],
                  "enabled=\(enabled) ws=\(t1?.name ?? "-") commit=\(sameCommit) file=\(file ?? "-") main=\(mainFile ?? "-") hooks=\(hooks()) typed=\(typed) there=\(there) ran=\(ran) cmd=\(cmd.arguments) alert=\(app.lastTaskAlert?.text ?? "-") screen=\(squeezed(tab?.surface.visibleText() ?? "").suffix(200))")
        } else { check(names[0], false, "repository made=\(made), sheet=\(app.newTaskSheet != nil)") }

        // 3: refusals in words; Create stays off; Cancel makes nothing.
        try? fm.createDirectory(atPath: wt + "/pre", withIntermediateDirectories: true)
        let refsBefore = await refCount()
        if let sheet = await openSheet() {
            var said: [String] = [], off: [Bool] = []
            for (name, branch) in [("a b", nil), ("ok1", "main"), ("pre", nil)] as [(String, String?)] {
                edit(sheet, sheet.name, name)
                if let branch { edit(sheet, sheet.branch, branch) }
                said.append(sheet.problems.stringValue)
                off.append(!sheet.alert.buttons[0].isEnabled)
                if branch != nil { edit(sheet, sheet.branch, name) }
            }
            // With a problem shown, everything fits in the sheet and the red line has its width.
            edit(sheet, sheet.name, "a b")
            let (fits, size) = onSheet(sheet)
            let cancelled = await answer(sheet.alert, 1)
            let refsAfter = await refCount()
            check(names[1], fits && off == [true, true, true] && said[0].contains("one word") && said[1].contains("already exists") && said[2].contains("already exists")
                    && cancelled && refsAfter == refsBefore && !fm.fileExists(atPath: wt + "/ok1") && !fm.fileExists(atPath: wt + "/a b"),
                  "fits=\(fits) \(size) off=\(off) said=\(said) cancelled=\(cancelled) refs \(refsBefore)→\(refsAfter)")
        } else { check(names[1], false, "no sheet") }

        // 4: who a worktree is, and what it saves.
        let removeItem = NSMenuItem(title: "Remove Task…", action: #selector(AppDelegate.removeTask(_:)), keyEquivalent: "")
        removeItem.identifier = NSUserInterfaceItemIdentifier("task.remove")
        if let t1, let folder = t1.workingDirectory {
            store.select(t1)
            let known = await wait(5) { GitBranches.shared.repository(folder) == "repo" && w.sidebar.rootView.items.first { $0.id == t1.id }?.repo == "repo" }
            let offered = app.validateMenuItem(removeItem)
            let header: String? = if case .repository(let s) = GitChanges.look(at: folder, counts: false) { s.mainRepository } else { nil }
            let mainWS = store.add(directory: main)
            GitBranches.shared.reload(main)
            try? await Task.sleep(for: .milliseconds(500))
            let mainPlain = mainWS.map { ws in GitBranches.shared.repository(main) == nil && w.sidebar.rootView.items.first { $0.id == ws.id }?.repo == nil } ?? false
            let mainOff = !app.validateMenuItem(removeItem)
            let plain = store.add(directory: root)
            let keys = { (ws: WorkspaceController?) in ws.flatMap { try? JSONEncoder().encode($0.saved) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }.map { Set($0.keys) } }
            let sameKeys = keys(t1) != nil && keys(t1) == keys(plain)
            for ws in [mainWS, plain].compactMap({ $0 }) { for t in ws.groups.flatMap(\.tabs) { _ = await prompt(t) }; store.close(ws, force: true) }
            store.select(t1)
            check(names[2], known && offered && header == "repo" && mainPlain && mainOff && sameKeys,
                  "known=\(known) offered=\(offered) header=\(header ?? "nil") main plain=\(mainPlain) main off=\(mainOff) keys=\(keys(t1).map { $0.sorted() } ?? []) vs \(keys(plain).map { $0.sorted() } ?? [])")
        } else { check(names[2], false, "no task workspace") }

        /// A task made directly (the sheet is checked above), opened as the workspace on screen.
        func task(_ name: String) async -> WorkspaceController? {
            let c = NewTask.add(main: main, branch: name, folder: wt + "/" + name, base: NewTask.Ref(name: "refs/heads/main", track: ""))
            guard await Task.detached(operation: { NewTask.create(c) }).value == nil, let ws = store.add(directory: wt + "/" + name) else { return nil }
            for t in ws.groups.flatMap(\.tabs) { _ = await prompt(t) }
            GitBranches.shared.reload(wt + "/" + name)
            return ws
        }
        func removeSheet() async -> RemoveTaskSheet? {
            app.removeTask(nil)
            guard await wait(5, { app.removeTaskSheet != nil && app.window.attachedSheet != nil }) else { return nil }
            return app.removeTaskSheet
        }

        // 5: a dirty task: nothing is removed; then committed: the folder goes, the branch stays.
        if let t2 = await task("t2") {
            let folder = wt + "/t2"
            try? "two\n".write(toFile: folder + "/a.txt", atomically: true, encoding: .utf8)
            try? "new\n".write(toFile: folder + "/new.txt", atomically: true, encoding: .utf8)
            var said = "", refusedKept = false, said2 = "", gone = false, alert = ""
            if let sheet = await removeSheet() {
                said = sheet.found.stringValue
                app.lastTaskAlertClear()
                _ = await answer(sheet.alert, 0)
                _ = await wait(5) { app.lastTaskAlert != nil }
                refusedKept = fm.fileExists(atPath: folder + "/new.txt") && store.all.contains { $0 === t2 } && app.lastTaskAlert?.title == "Couldn't remove the task."
            }
            _ = await sh("'\(git)' add -A && '\(git)' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m 'Task two'", in: folder)
            if let sheet = await removeSheet() {
                said2 = sheet.found.stringValue
                app.lastTaskAlertClear()
                _ = await answer(sheet.alert, 0)
                gone = await wait(8) { !fm.fileExists(atPath: folder) && !store.all.contains { $0 === t2 } && app.lastTaskAlert != nil }
                alert = (app.lastTaskAlert?.title ?? "") + " " + (app.lastTaskAlert?.text ?? "")
            }
            let kept = await ref("t2")
            check(names[3], said.contains("2 files are not committed (1 changed, 1 new)") && refusedKept && said2.contains("1 commit is only on t2") && said2.contains("not merged into main")
                    && gone && kept && alert.contains("The branch t2 stays") && alert.contains("git branch -D -- t2"),
                  "said=\(said) kept after refusal=\(refusedKept) said2=\(said2) gone=\(gone) branch kept=\(kept) alert=\(alert)")
        } else { check(names[3], false, "task t2 not made") }

        // 6: busy, then clean with an ignored file: folder, build/ and branch go.
        if let t3 = await task("t3"), let tab = t3.focusedTab {
            let folder = wt + "/t3"
            tab.surface.type("sleep 6", run: true)
            let busy = await wait(3) { tab.surface.needsConfirmClose }
            var off = false, saidBusy = ""
            if busy, let sheet = await removeSheet() {
                off = !sheet.alert.buttons[0].isEnabled
                saidBusy = sheet.found.stringValue
                _ = await answer(sheet.alert, 1)
            }
            _ = await wait(9) { !tab.surface.needsConfirmClose }
            try? fm.createDirectory(atPath: folder + "/build", withIntermediateDirectories: true)
            try? "x\n".write(toFile: folder + "/build/x", atomically: true, encoding: .utf8)
            // Alone in a window of its own: removing it leaves that window open with a fresh workspace (it once quit the app).
            store.select(t3)
            app.moveWorkspaceToNewWindow(nil)
            var listed = "", on = false, gone = false, windowKept = false
            if await wait(3, { app.windows.count == 2 }), let w2 = app.windows.last, w2.store.all.first === t3 {
                await bringToFront(w2, app: app)
                if let sheet = await removeSheet() {
                    listed = sheet.found.stringValue
                    on = sheet.alert.buttons[0].isEnabled
                    app.lastTaskAlertClear()
                    _ = await answer(sheet.alert, 0)
                    gone = await wait(8) { !fm.fileExists(atPath: folder) && !w2.store.all.contains { $0 === t3 } }
                }
                windowKept = app.windows.count == 2 && app.isOpen(w2) && w2.store.all.count == 1
                if let fresh = w2.store.all.first { for t in fresh.groups.flatMap(\.tabs) { _ = await prompt(t) }; w2.store.close(fresh, force: true) }
                _ = await wait(3) { app.windows.count == 1 }
                await bringToFront(w, app: app)
            }
            let branchGone = await !ref("t3")
            check(names[4], busy && off && saidBusy.contains("Quit it first") && listed.contains("build/") && on && gone && windowKept && branchGone && app.lastTaskAlert == nil,
                  "busy=\(busy) off=\(off) said=\(saidBusy) listed=\(listed) on=\(on) gone=\(gone) window kept=\(windowKept) branch gone=\(branchGone) alert=\(app.lastTaskAlert?.text ?? "-")")
        } else { check(names[4], false, "task t3 not made") }

        // 7–10: Remove Task's reads beside what git itself then does, in a repository of their own
        // under a stand-in home's .claude-edge (so only that home, given on purpose, makes it refused).
        let fakeHome = (main as NSString).deletingLastPathComponent + "/home", edge = fakeHome + "/.claude-edge/repo", edgeWT = edge + "-wt"
        let g = "'\(git)' -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c protocol.file.allow=always"
        let setup = "set -e; mkdir -p '\(fakeHome)/sub' '\(edge)'; cd '\(fakeHome)/sub'; \(g) init -q -b main; echo s > s.txt; \(g) add s.txt; \(g) commit -q -m Sub; "
            + "\(g) init -q --bare '\(fakeHome)/remote.git'; cd '\(edge)'; \(g) init -q -b main; echo one > a.txt; \(g) add a.txt; \(g) commit -q -m First; "
            + "\(g) remote add origin '\(fakeHome)/remote.git'; \(g) submodule add -q '\(fakeHome)/sub' sub; \(g) commit -q -m 'Add sub'; \(g) push -q origin main; "
            + "\(g) worktree add -q --detach '\(edgeWT)/d1' main; "
            + "\(g) worktree add -q -b u1 '\(edgeWT)/u1' main; \(g) worktree add -q -b u2 '\(edgeWT)/u2' main; "
            + "cd '\(edgeWT)/u2'; echo u > u.txt; \(g) add u.txt; \(g) commit -q -m 'Pushed then gone'; cd '\(edge)'; "
            + "\(g) push -q -u origin u1 u2; "
            + "\(g) update-ref -d refs/remotes/origin/u1; \(g) update-ref -d refs/remotes/origin/u2; "
            + "\(g) worktree add -q -b s1 '\(edgeWT)/s1' main; \(g) worktree add -q -b s2 '\(edgeWT)/s2' main; cd '\(edgeWT)/s2'; \(g) submodule -q update --init"
        let (edgeMade, edgeOut) = await sh(setup, in: main)
        func look(_ name: String, home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) async -> Result<NewTask.Removal, NewTask.Failure> {
            let folder = edgeWT + "/" + name
            return await Task.detached { NewTask.look(removing: folder, home: home, environment: environment) }.value
        }
        func describe(_ r: Result<NewTask.Removal, NewTask.Failure>) -> String {
            switch r {
            case .success(let r): "branch=\(r.branch ?? "nil") merged=\(r.merged) target=\(r.mergeTarget) lost=\(r.lost) submodules=\(r.submodules) unchecked=\(r.unchecked) said=\(NewTask.sentences(r))"
            case .failure(let f): "failure: \(f.message)"
            }
        }
        let setupNote = edgeMade == 0 ? "" : " setup=\(edgeMade) \(edgeOut.suffix(300))"

        // 7: detached, clean, then with a commit of its own.
        let clean = await look("d1")
        _ = await sh("echo d > d.txt && \(g) add d.txt && \(g) commit -q -m 'Detached work'", in: edgeWT + "/d1")
        let short = await sh("'\(git)' rev-parse --short HEAD", in: edgeWT + "/d1").1.trimmingCharacters(in: .whitespacesAndNewlines)
        let onBranches = await sh("'\(git)' for-each-ref --contains HEAD refs/heads refs/remotes", in: edgeWT + "/d1").1.trimmingCharacters(in: .whitespacesAndNewlines)
        let worked = await look("d1")
        if case .success(let c) = clean, case .success(let w2) = worked {
            check(names[5], c.branch == nil && c.lost.isEmpty && c.unchecked.isEmpty && NewTask.sentences(c) == ["Nothing is lost: the folder is clean."]
                    && onBranches.isEmpty && w2.lost == ["\(short) Detached work"] && NewTask.sentences(w2).joined().contains("1 commit is on no branch"),
                  "clean: \(describe(clean)) | with a commit (\(short), on branches: \(onBranches.isEmpty ? "none" : onBranches)): \(describe(worked))")
        } else { check(names[5], false, "clean: \(describe(clean)) | with a commit: \(describe(worked))\(setupNote)") }

        // 8: upstream deleted after a push; git's own branch -d is the judge, once the folder is gone.
        let gone1 = await look("u1"), gone2 = await look("u2")
        let tracking = await sh("'\(git)' status -sb | head -1", in: edgeWT + "/u1").1.trimmingCharacters(in: .whitespacesAndNewlines)
        let d1 = await sh("\(g) worktree remove -- '\(edgeWT)/u1' && \(g) branch -d -- u1", in: edge).0
        let d2 = await sh("\(g) worktree remove -- '\(edgeWT)/u2' && \(g) branch -d -- u2", in: edge).0
        if case .success(let a) = gone1, case .success(let b) = gone2 {
            check(names[6], tracking.contains("[gone]") && a.merged && a.mergeTarget == "main (checked out in repo)" && a.lost.isEmpty && a.unchecked.isEmpty && d1 == 0
                    && !b.merged && b.lost.count == 1 && b.lost[0].hasSuffix(" Pushed then gone") && b.unchecked.isEmpty && d2 != 0
                    && NewTask.sentences(b).joined().contains("not merged into main"),
                  "status: \(tracking) | u1: \(describe(gone1)) git branch -d=\(d1) | u2: \(describe(gone2)) git branch -d=\(d2)\(setupNote)")
        } else { check(names[6], false, "u1: \(describe(gone1)) | u2: \(describe(gone2))\(setupNote)") }

        // 9: populated (s2) and not (s1); git worktree remove is the judge.
        let s1 = await look("s1"), s2 = await look("s2")
        let r2 = await sh("\(g) worktree remove -- '\(edgeWT)/s2'", in: edge).0, kept2 = fm.fileExists(atPath: edgeWT + "/s2/sub/s.txt")
        let r1 = await sh("\(g) worktree remove -- '\(edgeWT)/s1'", in: edge).0
        if case .success(let a) = s1, case .success(let b) = s2 {
            check(names[7], !a.submodules && r1 == 0 && b.submodules && r2 != 0 && kept2 && NewTask.sentences(b).joined().contains("submodules"),
                  "s1: \(describe(s1)) git remove=\(r1) | s2: \(describe(s2)) git remove=\(r2) kept=\(kept2)\(setupNote)")
        } else { check(names[7], false, "s1: \(describe(s1)) | s2: \(describe(s2))\(setupNote)") }

        // 10: the agents' folders, by home, CLAUDE_CONFIG_DIR and CODEX_HOME, for both sheets' checks.
        let byHome = await look("d1", home: fakeHome, environment: [:]), byClaude = await look("d1", home: "/nowhere", environment: ["CLAUDE_CONFIG_DIR": edge])
        let byCodex = await look("d1", home: "/nowhere", environment: ["CODEX_HOME": edgeWT + "/d1"]), elsewhere = await look("d1", home: "/nowhere", environment: [:])
        let refused = { (r: Result<NewTask.Removal, NewTask.Failure>) in if case .failure(let f) = r { f.message.contains("removes nothing under") } else { false } }
        var creates: [String] = []
        if case .success(let repository) = await Task.detached(operation: { NewTask.repository(at: edge) }).value {
            let sheet = NewTaskSheet(repository: repository)
            edit(sheet, sheet.name, "ok2")
            for (home, environment) in [(fakeHome, [:]), ("/nowhere", ["CLAUDE_CONFIG_DIR": edge]), ("/nowhere", ["CODEX_HOME": edgeWT + "/ok2"]), ("/nowhere", [:])] as [(String, [String: String])] {
                sheet.home = home
                sheet.environment = environment
                sheet.refresh()
                creates.append((sheet.alert.buttons[0].isEnabled ? "on" : "off") + (sheet.problems.stringValue.contains("creates nothing under") ? " refused" : ""))
            }
        }
        check(names[8], refused(byHome) && refused(byClaude) && refused(byCodex) && !refused(elsewhere) && creates == ["off refused", "off refused", "off refused", "on"],
              "remove: home \(describe(byHome)) | CLAUDE_CONFIG_DIR \(describe(byClaude)) | CODEX_HOME \(describe(byCodex)) | elsewhere \(describe(elsewhere)) | create: \(creates)\(setupNote)")

        // 11: the real field editor typing (not a stringValue set): a long problem line more than the
        // room kept for three makes the sheet grow mid-edit, and the edit must go on as it was.
        if let sheet = await openSheet() {
            let sheetWindow = sheet.alert.window
            sheet.environment = ["CODEX_HOME": main]
            let focused = sheetWindow.makeFirstResponder(sheet.name), editor = sheet.name.currentEditor() as? NSTextView
            final class Count: @unchecked Sendable { var n = 0 } // posted on the main thread, where it is read
            let ended = Count()
            let token = NotificationCenter.default.addObserver(forName: NSControl.textDidEndEditingNotification, object: sheet.name, queue: nil) { _ in ended.n += 1 }
            // The sheet window itself must grow, by as much as the room for the fields: the accessory's
            // frame alone says nothing (a layout pass sizes it to its content whether the sheet grew or not).
            let visible = sheetWindow.isVisible, before = sheet.fitted, windowBefore = sheetWindow.frame.height
            editor?.insertText("a b", replacementRange: NSRange(location: NSNotFound, length: 0))
            let grown = sheet.fitted > before + 0.5 && abs((sheetWindow.frame.height - windowBefore) - (sheet.fitted - before)) <= 1
            let kept = sheetWindow.firstResponder === editor && sheet.name.currentEditor() === editor
            editor?.insertText("c", replacementRange: NSRange(location: NSNotFound, length: 0))
            let typed = sheet.name.stringValue == "a bc" && editor?.selectedRange() == NSRange(location: 4, length: 0)
            let said = sheet.problems.stringValue.contains("creates nothing under")
            let (fits, place) = onSheet(sheet)
            NotificationCenter.default.removeObserver(token)
            let cancelled = await answer(sheet.alert, 1)
            check(names[9], visible && focused && editor != nil && grown && fits && kept && ended.n == 0 && typed && said && cancelled,
                  "visible=\(visible) focused=\(focused) editor=\(editor != nil) room \(before)→\(sheet.fitted) window \(windowBefore)→\(sheetWindow.frame.height) kept=\(kept) ended=\(ended.n) name=\(sheet.name.stringValue) caret=\(editor.map { NSStringFromRange($0.selectedRange()) } ?? "-") said=\(said) cancelled=\(cancelled) fits=\(fits) \(place)")
        } else { check(names[9], false, "no sheet") }

        // 12: within the room kept for three problem lines nothing moves: the Task name field's place
        // in the sheet window and the window's height, after a layout pass, as lines come and go.
        if let sheet = await openSheet() {
            let sheetWindow = sheet.alert.window, room = sheet.fitted
            func spot() -> String {
                sheetWindow.layoutIfNeeded()
                let lines = sheet.problems.isHidden ? 0 : sheet.problems.stringValue.split(separator: "\n").count
                return "\(lines):\(Int(sheet.name.convert(sheet.name.bounds, to: nil).minY))/\(Int(sheetWindow.frame.height))"
            }
            var spots = [spot()]
            for (field, text) in [(sheet.name, "still"), (sheet.branch, "main"), (sheet.name, "still x"), (sheet.name, "still"), (sheet.branch, "still")] {
                edit(sheet, field, text)
                spots.append(spot())
            }
            let places = Set(spots.map { $0.split(separator: ":")[1] }), most = spots.compactMap { Int($0.split(separator: ":")[0]) }.max() ?? 0
            let cancelled = await answer(sheet.alert, 1)
            check(names[10], places.count == 1 && sheet.fitted == room && most >= 2 && cancelled,
                  "lines:fieldY/windowHeight \(spots) room \(room)→\(sheet.fitted) cancelled=\(cancelled)")
        } else { check(names[10], false, "no sheet") }

        if let t1 { store.close(t1, force: true) }
        store.select(start)
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
    }

    /// The Git panel: git's output parsed (pure), then a repository made in the test folder, read by
    /// running git, listed by area with its counts, and a file's diff opened by selecting it. The
    /// repository's own clean filter never runs, and a file named "*.txt" is that file, not a pattern.
    func runGitPanel(app: AppDelegate, a: Tab) async {
        let window = app.window!, host = app.inspector!
        let pure = GitChanges.selfCheck() + DiffModel.splitSelfCheck()
        // The side-by-side pairs are made again for the next diff, not kept from the one before.
        let pairs = [DiffCache.split("@@ -1 +1 @@\n-a\n+b\n"), DiffCache.split("@@ -1 +1 @@\n-x\n+y\n")].map { $0.map(DiffModel.spoken).joined(separator: " / ") }
        let cached = pairs == ["@@ -1 +1 @@ / Line 1 removed: a. Line 1 added: b", "@@ -1 +1 @@ / Line 1 removed: x. Line 1 added: y"]
        guard let git = GitChanges.executable else { check("the Git panel lists a repository's changes and opens a diff", false, "no git on this Mac"); return }
        let repo = dir.appendingPathComponent("git-panel", isDirectory: true).path
        let ran = dir.appendingPathComponent("git-filter-ran").path
        // A git run that outlasts its limit (a test-only alias whose shell sleeps, as a hung filter
        // would) is killed and said to be, and returns soon after: the sleep, git's grandchild, holds
        // the pipe and must die with git. A quick run is not killed. Off the main thread.
        let started = Date()
        let (slow, quick) = await Task.detached {
            (GitChanges.run(["-c", "alias.slowly=!sleep 12", "slowly"], in: "/", timeout: 0.3)?.timedOut, GitChanges.run(["--version"], in: "/")?.timedOut)
        }.value
        let slowEnded = Date().timeIntervalSince(started)
        // The new second line is long, so the side-by-side view has to scroll to its end.
        let longLine = "second line" + String(repeating: " long", count: 100)
        // Without the developer's own git settings (commit signing, global hooks would get in the way).
        let script = "set -e; export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; mkdir -p '\(repo)'; cd '\(repo)'; g='\(git)'; $g init -q -b main; "
            + "printf 'one\\n' > a.txt; printf 'star\\n' > '*.txt'; $g add a.txt '*.txt'; $g -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m 'First commit'; "
            + "printf 'ONE\\n\(longLine)\\n' > a.txt; printf 'star\\nstar two\\n' > '*.txt'; { seq 1 200; printf 'tail \(longLine)\\n'; } > b.txt; $g add b.txt; printf 'c\\n' > 'c d.txt'; mkdir newdir; printf 'x\\n' > newdir/x.txt; "
            // Set last, so only Termspace's own reads could run it.
            + "echo 'a.txt filter=mark' > .git/info/attributes; $g config filter.mark.clean 'touch \(ran); cat'; $g config filter.mark.required true"
        let (made, _) = await Self.run("/bin/sh", ["-c", script])
        let status: GitStatus? = if case .repository(let s) = GitChanges.look(at: repo) { s } else { nil }
        let files = status?.files.map { "\($0.area.rawValue) \($0.code) \($0.path) \($0.added.map(String.init) ?? "-")/\($0.removed.map(String.init) ?? "-")" } ?? []
        let read = made == 0 && status?.branch == "main" && status?.lastSubject == "First commit"
            && files == ["staged A b.txt 201/0", "unstaged M *.txt 1/0", "unstaged M a.txt 2/1", "untracked ? c d.txt -/-", "untracked ? newdir/x.txt -/-"]
            && GitChanges.look(at: dir.path) == .notRepository
        // Where counting lines was too slow, the list is still read, without counts.
        let uncounted: GitStatus? = if case .repository(let s) = GitChanges.look(at: repo, counts: false) { s } else { nil }
        let live = uncounted?.files.map(\.path) == status?.files.map(\.path) && uncounted?.files.allSatisfy { $0.added == nil } == true && uncounted?.countsSlow == true
        app.testGitDirectory = repo
        if !app.content.inspectorShown { app.toggleInspector(nil) }
        host.rootView.select(.git)
        let listed = await wait(6) { host.rootView.state.git?.files.count == 5 }
        host.rootView.selectFile(host.rootView.state.git?.files.first { $0.path == "*.txt" })
        let literal = await wait(6) { host.rootView.state.gitDiff?.contains("+star two") == true }
            && host.rootView.state.gitDiff?.contains("second line") == false
        // The diff's scroll view: the one whose content is widest (the long line's).
        func diffScroll() -> NSScrollView? {
            func scrolls(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(scrolls) }
            return scrolls(host).max { ($0.documentView?.frame.width ?? 0) < ($1.documentView?.frame.width ?? 0) }
        }
        // In the unified view a long line far below the first screen of rows (b.txt's 201st, never
        // built while it is out of sight) can still be scrolled to its end: the content holds it.
        let longWidth = (longLine as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]).width
        host.rootView.selectFile(host.rootView.state.git?.files.first { $0.path == "b.txt" })
        let offscreen = await wait(6) { host.rootView.state.gitDiff?.contains("+tail second line") == true }
        try? await Task.sleep(for: .milliseconds(200)) // laid out
        let unifiedContent = diffScroll()?.documentView?.frame.width ?? 0
        let unifiedEnd = offscreen && unifiedContent >= 76 + 22 + 5 * 7 + longWidth // its numbers, marker, "tail " and the line
        host.rootView.selectFile(host.rootView.state.git?.files.first { $0.path == "a.txt" })
        let diff = await wait(6) { host.rootView.state.gitDiff?.contains("+second line") == true }
        let filterRan = FileManager.default.fileExists(atPath: ran)
        try? await Task.sleep(for: .milliseconds(200))
        note("inspector-git", save(windowImage(window, surfaces: [a.surface]), "inspector-git.png") ? "inspector-git.png" : "failed")
        // Side by side once the card is wide enough (the expanded review in a 1500 pt window), unified
        // when it is not, with the choice kept for when it is wide again.
        let frame = window.frame
        window.setContentSize(NSSize(width: 1500, height: window.contentView?.frame.height ?? 800))
        window.contentView?.layoutSubtreeIfNeeded()
        host.rootView.expandReview()
        let wide = await wait(3) { host.rootView.state.gitExpanded && DiffModel.fitsSplit(host.frame.width - 24) }
        let wideWidth = host.frame.width
        try? await Task.sleep(for: .milliseconds(300))
        let unifiedFirst = !host.rootView.state.on("diff.split") && !sideBySide(window, host)
        host.rootView.toggle("diff.split")
        let split = await wait(3) { host.rootView.state.on("diff.split") && sideBySide(window, host) }
        note("inspector-git-split", save(windowImage(window, surfaces: [a.surface]), "inspector-git-split.png") ? "inspector-git-split.png" : "failed")
        // The long line's end can be scrolled to: at the farthest scroll it ends inside its half, and
        // the halves are still side by side there (their numbers and fills stay put).
        var reach = "no scroll view", reachesEnd = false
        if let s = diffScroll(), let doc = s.documentView {
            let visible = s.contentView.bounds.width
            reachesEnd = doc.frame.width - visible + (visible - 1) / 2 - 60 >= longWidth
            reach = "content \(Int(doc.frame.width)) of \(Int(visible)) for a \(Int(longWidth)) pt line"
            s.contentView.scroll(to: NSPoint(x: doc.frame.width - visible, y: s.contentView.bounds.minY))
            s.reflectScrolledClipView(s.contentView)
        }
        let scrolledSplit = await wait(3) { sideBySide(window, host) }
        note("inspector-git-split-end", save(windowImage(window, surfaces: [a.surface]), "inspector-git-split-end.png") ? "inspector-git-split-end.png" : "failed")
        host.rootView.expandReview()
        let narrow = await wait(3) { !host.rootView.state.gitExpanded && !DiffModel.fitsSplit(host.frame.width - 24) }
        // Waited for, not one picture after a fixed pause: the split was on screen just before.
        let unified = await wait(3) { !sideBySide(window, host) }
        let narrowFallback = narrow && host.rootView.state.on("diff.split") && unified
        host.rootView.expandReview()
        let again = await wait(3) { sideBySide(window, host) }
        host.rootView.toggle("diff.split")
        if host.rootView.state.gitExpanded { host.rootView.expandReview() }
        window.setFrame(frame, display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        host.rootView.selectFile(nil)
        host.rootView.select(.session)
        app.testGitDirectory = nil
        check("the Git panel lists a repository's changes by area with their counts and opens a file's diff, side by side when wide enough and unified when not",
              pure.isEmpty && cached && read && live && listed && diff && literal && !filterRan && slow == true && quick == false && slowEnded < 6
                && wide && unifiedFirst && unifiedEnd && split && reachesEnd && scrolledSplit && narrowFallback && again && !host.rootView.state.on("diff.split"),
              pure.joined(separator: "; ") + " made=\(made) live=\(live) branch=\(status?.branch ?? "-") files=\(files) listed=\(listed) diff=\(diff) literal=\(literal) filterRan=\(filterRan) slow=\(String(describing: slow)) quick=\(String(describing: quick))"
                + " cached=\(cached ? "true" : "\(pairs)") wide=\(wide):\(Int(wideWidth)) unifiedFirst=\(unifiedFirst) unifiedEnd=\(unifiedEnd):\(Int(unifiedContent)) split=\(split) end=\(reachesEnd):\(scrolledSplit) (\(reach)) narrowFallback=\(narrowFallback) again=\(again)")
    }

    /// The Claude Code plugin that ships in the app, and the channel it reports through: its own
    /// script tests, then the real scripts run in a real tab. No Claude Code is started.
    func runClaudeCode(app: AppDelegate, a: Tab) async {
        let window = app.window!, d = dir.path
        let pure = ClaudeStatus.selfCheck() + ClaudeCodeIntegration.selfCheck(in: dir)
        check("Claude Code: status documents are read and the install steps are right", pure.isEmpty, pure.joined(separator: "; "))

        // The plugin's own tests, run from the copy in the app: this also proves the hidden
        // manifest folder was bundled and the hook script kept its executable bit.
        let plugin = Bundle.main.resourceURL!.appendingPathComponent("claude-code")
        let (status, output) = await Self.run("/bin/sh", [plugin.appendingPathComponent("test.sh").path])
        let last = output.split(separator: "\n").last.map(String.init) ?? ""
        check("the bundled Claude Code plugin passes its own script tests", status == 0 && last.hasPrefix("all ") && last.hasSuffix("checks passed"),
              "exit \(status): " + output.split(separator: "\n").filter { $0.hasPrefix("FAIL") }.prefix(3).joined(separator: " | ") + " " + last)

        // Claude Code sessions, from a hand-made Claude Code folder (never the user's). At a prompt the
        // shell itself is the job in front of the tab; a `claude` started there is found the same way.
        let sessions = ClaudeSessions.selfCheck(in: dir)
        let shell = await runInShell("echo $$ > '\(d)/pid-front.txt'", expecting: "pid-front.txt", in: window)
        let front = a.surface.foregroundProcesses
        check("Claude Code sessions are found from the job in front of a tab and read from their transcripts",
              sessions.isEmpty && shell != nil && front.first.map { String($0) } == shell,
              sessions.joined(separator: "; ") + " front=\(front) shell=\(shell ?? "-")")
        // Codex sessions, from a hand-made Codex home (never the user's), held open for writing by
        // this process as Codex holds its own.
        let codex = CodexSessions.selfCheck(in: dir)
        check("Codex sessions are found from the session file the tab's process writes, and read as it grows", codex.isEmpty, codex.joined(separator: "; "))

        // In a real tab: the status line script leaves its document under this tab's id, and the app reads it.
        let folder = app.statusFolder!
        let env = await runInShell("echo \"$TERMSPACE_TAB_ID $TERMSPACE_STATUS_DIR\" > '\(d)/claude-env.txt'", expecting: "claude-env.txt", in: window)
        check("every terminal knows its tab and the status folder", env == "\(a.id.uuidString) \(folder.url.path)", env ?? "no file")
        let document = #"{"session_id":"selftest","model":{"display_name":"Opus"},"context_window":{"used_percentage":8},"cost":{"total_cost_usd":1.5}}"#
        // The script runs as part of a command that has not ended (`read` waits for a Return), as
        // it does under Claude Code: when the command ends the status is cleared (below).
        let statusLine = "printf '\(document)' | sh '\(plugin.path)/statusline.sh' > /dev/null"
        type("\(statusLine); read x\r", in: window)
        let read = await wait(5) { folder.statuses[a.id] == ClaudeStatus(model: "Opus", contextUsedPercent: 8, costUSD: 1.5) }
        check("Claude Code's status line reaches the app for the tab it ran in", read, "\(String(describing: folder.statuses[a.id]))")

        // The status bar: what Claude Code's status line says in the tab with the keyboard.
        let bar = app.content.statusBar
        let shown = await wait(3) { bar.plain.contains("Claude · Opus") && bar.plain.contains("Context 8%") && app.inspector.rootView.state.presentation.cost == 1.5 }
        let right = bar.plain
        let here = a.directory.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "no folder"
        // Return ends the `read` and with it the command: the shell is back at its prompt, in
        // the folder it was in. No Claude Code is in front there then, so its status goes, also
        // when no session said it ended.
        type("\r", in: window)
        let cleared = await wait(5) { folder.statuses[a.id] == nil }
        check("when the command in a tab's shell has ended, the tab's Claude Code status is cleared", read && cleared, "shown=\(read) cleared=\(cleared)")
        // Back at the prompt: a plain terminal's folder and machine, no session parts.
        let emptied = await wait(3) { !bar.plain.contains("Claude") && bar.plain.contains(here) && bar.plain.hasSuffix(InspectorFormat.machine) }
        check("the status bar says what Claude Code reports in the tab with the keyboard, and a plain terminal's folder and machine",
              shown && emptied && bar.attentionText.isEmpty, "with=\(right) after=\(bar.plain) emptied=\(emptied)")

        // The hooks' escape sequences, written by the real script into the real terminal.
        var seen: [String] = []
        let previous = a.surface.onEvent
        a.surface.onEvent = { event in
            if case .progress(let state, _) = event { seen.append("\(state)") }
            if case .notification(let title, let body) = event { seen.append("\(title): \(body)") }
            previous?(event)
        }
        let hook = "'\(plugin.path)/hooks/signal.sh'"
        let needsInput = #"{"hook_event_name":"Notification","notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}"#
        type("\(hook) busy </dev/null | jq -j .terminalSequence; sleep 0.3; printf '\(needsInput)' | \(hook) notify | jq -j .terminalSequence; sleep 0.3; \(hook) idle </dev/null | jq -j .terminalSequence\r", in: window)
        let signalled = await wait(6) { seen.count >= 3 }
        a.surface.onEvent = previous
        check("the plugin's hooks reach the tab: working, needs you, stopped",
              signalled && seen.first == "busy" && seen.last == "none" && seen.contains { $0.hasPrefix("Claude Code: ") }, "\(seen)")

        // The tab's document goes when its session ends: by the hook, while the shell is still
        // away from its prompt (the second `read`), so it is not the prompt that cleared it.
        type("\(statusLine); read x; printf '{\"session_id\":\"selftest\"}' | \(hook) end; read x\r", in: window)
        let back = await wait(5) { folder.statuses[a.id] != nil }
        type("\r", in: window)
        let ended = await wait(5) { folder.statuses[a.id] == nil }
        check("the status goes away when the Claude Code session ends", back && ended, "there=\(back) gone=\(ended)")
        type("\r", in: window)
        _ = await runInShell("echo back > '\(d)/claude-back.txt'", expecting: "claude-back.txt", in: window)

        // And with the tab: a second tab leaves a document, then closes.
        var closedWithTab = false
        if let other = app.workspace.addTab() {
            _ = await prompt(other)
            _ = await shellPID("claude-tab", in: window)
            // A bell in the tab behind: the status bar counts it, and a click on the count goes there.
            a.surface.onEvent?(.bell)
            let counted = await wait(3) { bar.attentionText == "1 needs attention" }
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(150)) // drawn
            // A real click on the count, which sits at the bar's right end.
            click(at: NSPoint(x: bar.bounds.maxX - 40, y: bar.bounds.midY), of: bar, in: window)
            let went = await wait(3) { app.workspace.focusedTab === a && window.firstResponder === a.surface && bar.attentionText.isEmpty }
            check("a click on the status bar's attention count goes to the tab that wants it", counted && went, "counted=\(counted) went=\(went)")
            app.workspace.selectTab(other)
            _ = await wait(3) { window.firstResponder === other.surface }
            let file = folder.url.appendingPathComponent("\(other.id.uuidString).json")
            type("\(statusLine); read x\r", in: window)
            let written = await wait(5) { folder.statuses[other.id] != nil && FileManager.default.fileExists(atPath: file.path) }
            // A half-written document a stopped status line run left behind goes too.
            let half = folder.url.appendingPathComponent("\(other.id.uuidString).json.123.tmp")
            try? Data("{".utf8).write(to: half)
            let halfMade = FileManager.default.fileExists(atPath: half.path)
            app.workspace.close(other, force: true)
            closedWithTab = written && halfMade && folder.statuses[other.id] == nil
                && !FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: half.path)
            _ = await wait(3) { window.firstResponder === a.surface && TerminalSurfaceView.pendingFrees == 0 }
        }
        check("a closing tab takes its Claude Code status with it", closedWithTab)

        // The folder is only ever read as documents: a pipe, a link and an oversized file left
        // under tab-like names are skipped at once (a pipe would otherwise hold the main thread),
        // and a folder that is deleted is made and watched again.
        let ids = [UUID(), UUID(), UUID()]
        func entry(_ id: UUID) -> String { folder.url.appendingPathComponent("\(id.uuidString).json").path }
        // What really lies under that name (not following a link), and how big it is.
        func found(_ id: UUID) -> (kind: mode_t, size: Int) {
            var info = stat()
            return lstat(entry(id), &info) == 0 ? (info.st_mode & S_IFMT, Int(info.st_size)) : (0, 0)
        }
        mkfifo(entry(ids[0]), 0o600)
        // The link leads to a good status document outside the folder, and the oversized file is
        // a good document padded with spaces: only the reader's own guards can turn them down.
        let outside = dir.appendingPathComponent("outside-status.json")
        try? Data(document.utf8).write(to: outside)
        try? FileManager.default.createSymbolicLink(atPath: entry(ids[1]), withDestinationPath: outside.path)
        try? Data((document + String(repeating: " ", count: StatusFolder.largestDocument)).utf8).write(to: URL(fileURLWithPath: entry(ids[2])))
        // The three must really be there as a pipe, a link and a too-big file: were one missing,
        // its id would simply be absent and "skipped" would say nothing.
        let fixtures = StatusFolder.document(at: outside.path).flatMap(ClaudeStatus.parse) != nil
            && ClaudeStatus.parse(Data((document + String(repeating: " ", count: StatusFolder.largestDocument)).utf8)) != nil
            && found(ids[0]).kind == S_IFIFO && found(ids[1]).kind == S_IFLNK
            && found(ids[2]).kind == S_IFREG && found(ids[2]).size > StatusFolder.largestDocument
        let began = Date()
        folder.reload()
        let pipe = Date().timeIntervalSince(began) < 0.5 && folder.statuses[ids[0]] == nil
        let link = folder.statuses[ids[1]] == nil, oversized = folder.statuses[ids[2]] == nil
        let skipped = fixtures && pipe && link && oversized
        try? FileManager.default.removeItem(at: folder.url)
        let remade = await wait(3) { FileManager.default.fileExists(atPath: folder.url.path) }
        type("\(statusLine); read x\r", in: window)
        let watchedAgain = await wait(5) { folder.statuses[a.id] != nil }
        type("\r", in: window)
        _ = await wait(5) { folder.statuses[a.id] == nil }
        check("the status folder skips what is not a plain document, and comes back when it is deleted",
              skipped && remade && watchedAgain, "fixtures=\(fixtures) pipe=\(pipe) link=\(link) oversized=\(oversized) remade=\(remade) watchedAgain=\(watchedAgain)")

        // The install command: the plugin is copied to the app's own folder (the test's, in a
        // test run), the sheet shows the steps, its buttons copy what gets pasted, Done gives
        // the keyboard back. Nothing under ~/.claude is touched.
        let pasteboard = NSPasteboard.general
        let clipboard: [NSPasteboardItem] = (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        window.makeFirstResponder(nil) // so "Done gives the keyboard back" can fail
        app.installClaudeCodeIntegration(nil)
        let sheetUp = await wait(3) { window.attachedSheet != nil && app.claudeCodeSheet != nil }
        let copied = app.supportFolder.appendingPathComponent("claude-code")
        let installed = FileManager.default.isExecutableFile(atPath: copied.appendingPathComponent("hooks/signal.sh").path)
            && FileManager.default.fileExists(atPath: copied.appendingPathComponent(".claude-plugin/plugin.json").path)
        app.claudeCodeSheet?.copyCommands.performClick(nil)
        let commands = pasteboard.string(forType: .string) ?? ""
        app.claudeCodeSheet?.copySettings.performClick(nil)
        let entry = pasteboard.string(forType: .string) ?? ""
        pasteboard.clearContents()
        pasteboard.writeObjects(clipboard) // every item and type that was there
        // A fresh copy needs no update; one whose script was changed does (a script in a
        // subfolder: the comparison goes all the way down); no copy at all does not.
        let fresh = !ClaudeCodeIntegration.needsUpdate(bundled: plugin, installed: copied)
        try? "# an older script\n".write(to: copied.appendingPathComponent("hooks/signal.sh"), atomically: true, encoding: .utf8)
        let stale = ClaudeCodeIntegration.needsUpdate(bundled: plugin, installed: copied)
        let updates = fresh && stale && !ClaudeCodeIntegration.needsUpdate(bundled: plugin, installed: dir.appendingPathComponent("no-such-copy"))
        if let sheet = window.attachedSheet { Self.buttons(in: sheet.contentView).first { $0.title == "Done" }?.performClick(nil) }
        let closed = await wait(3) { window.attachedSheet == nil && app.claudeCodeSheet == nil && window.firstResponder === a.surface }
        check("Install Claude Code Integration copies the plugin, shows the steps, and its buttons copy the commands and the settings entry",
              sheetUp && installed && updates && closed && commands.contains("claude plugin marketplace add") && commands.contains(copied.path)
                && entry.hasPrefix("\"statusLine\"") && entry.contains("statusline.sh"),
              "sheet=\(sheetUp) installed=\(installed) updates=\(updates) closed=\(closed) commands=\(commands.prefix(40)) entry=\(entry.prefix(30))")
        type("clear\r", in: window)
    }

    /// Runs a program and returns its exit status and everything it printed, without blocking the main thread.
    static func run(_ path: String, _ arguments: [String]) async -> (Int32, String) {
        await withCheckedContinuation { continuation in
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            process.terminationHandler = { finished in
                let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                continuation.resume(returning: (finished.terminationStatus, text))
            }
            do { try process.run() } catch { continuation.resume(returning: (-1, "\(error)")) }
        }
    }

    /// A pane's header: the "…" menu and the maximise button, each acting on its own pane.
    /// Starts and ends with one pane and the keyboard in `a`.
    func runPaneHeader(app: AppDelegate, a: Tab) async {
        let window = app.window!, ws = app.workspace!
        func header(of tab: Tab) -> TabStripView? { ws.group(of: tab).flatMap { ws.view(for: $0) }.flatMap { Self.views(TabStripView.self, in: $0).first } }
        let state = { "groups=\(ws.groups.count) tabs=\(ws.groups.map(\.tabs.count)) zoomed=\(ws.zoomedGroup != nil)" }
        let menuCheck = "a pane's \"…\" menu lists its commands without shortcuts and runs them on that pane"
        let buttonCheck = "the header's maximise button zooms its own pane and shows it, and again brings the others back"
        guard let headerA = header(of: a), ws.groups.count == 1 else {
            check(menuCheck, false, state())
            check(buttonCheck, false, state())
            return
        }
        // The menu is modal, so it is driven as a menu, not clicked.
        window.layoutIfNeeded()
        let menu = headerA.makeMenu()
        // With one pane there is nothing to zoom: the item is off and the button is not there.
        let listed = menu.items.map(\.title) == ["New Tab", "Split Right", "Split Down", "Rename Tab", "Zoom Pane", "Close Tab"]
            && menu.items.allSatisfy { $0.keyEquivalent.isEmpty } && !menu.items[4].isEnabled && headerA.zoomButton.isHidden
        menu.performActionForItem(at: 0) // New Tab
        let opened = await wait(3) { ws.groups.count == 1 && ws.groups[0].tabs.count == 2 && ws.focusedTab !== a }
        var renamed = false, closed = false
        if opened, let t = ws.focusedTab {
            _ = await prompt(t)
            _ = await shellPID("menu-tab", in: window)
            headerA.makeMenu().performActionForItem(at: 3) // Rename Tab: the tab in front
            try? await Task.sleep(for: .milliseconds(300))
            type("menu\r", in: window)
            renamed = await wait(3) { t.displayTitle == "menu" && window.firstResponder === t.surface }
            headerA.makeMenu().performActionForItem(at: 5) // Close Tab: its shell is idle, so no question
            closed = await wait(3) { ws.groups[0].tabs.count == 1 && window.firstResponder === a.surface }
            closed = closed && window.attachedSheet == nil
            if window.attachedSheet != nil { confirmSheet(in: window) } // don't let a wrong sheet swallow the rest of the run
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        }
        headerA.makeMenu().performActionForItem(at: 1) // Split Right
        let split = await wait(3) { ws.groups.count == 2 && ws.focusedTab !== a }
        var zoomedByMenu = false, ticked = false, unzoomedByMenu = false
        var buttonThere = false, zoomedByButton = false, saysSo = false, unzoomedByButton = false
        if split, let b = ws.focusedTab, let groupA = ws.group(of: a), let groupB = ws.group(of: b) {
            _ = await prompt(b)
            _ = await shellPID("menu-split", in: window)
            // Zoom Pane from the menu of the pane that does not have the keyboard: it is that
            // pane that fills the workspace, and it takes the keyboard.
            headerA.makeMenu().performActionForItem(at: 4)
            zoomedByMenu = await wait(3) { ws.zoomedGroup === groupA && window.firstResponder === a.surface && !b.surface.visible }
            let again = headerA.makeMenu()
            ticked = again.items[4].state == .on && again.items[4].isEnabled
            again.performActionForItem(at: 4)
            unzoomedByMenu = await wait(3) { ws.zoomedGroup == nil && b.surface.visible && window.firstResponder === a.surface }

            // The maximise button of the other pane, with a real click.
            window.layoutIfNeeded()
            if let headerB = header(of: b) {
                buttonThere = !headerB.zoomButton.isHidden && !headerA.zoomButton.isHidden
                click(headerB.zoomButton, in: window)
                zoomedByButton = await wait(3) { ws.zoomedGroup === groupB && window.firstResponder === b.surface && !a.surface.visible }
                window.layoutIfNeeded() // the pane has moved: it fills the workspace now
                saysSo = headerB.zoomButton.accessibilityLabel() == "Unzoom pane" && headerB.zoomButton.symbol.hasPrefix("arrow.down.right")
                click(headerB.zoomButton, in: window)
                unzoomedByButton = await wait(3) { ws.zoomedGroup == nil && a.surface.visible && window.firstResponder === b.surface }
                window.layoutIfNeeded()
                saysSo = saysSo && headerB.zoomButton.accessibilityLabel() == "Zoom pane"
            }
            ws.close(b, force: true)
        }
        check(menuCheck, listed && opened && renamed && closed && split && zoomedByMenu && ticked && unzoomedByMenu,
              "listed=\(listed) newTab=\(opened) renamed=\(renamed) closed=\(closed) split=\(split) zoom=\(zoomedByMenu) ticked=\(ticked) unzoom=\(unzoomedByMenu)")
        check(buttonCheck, buttonThere && zoomedByButton && saysSo && unzoomedByButton && a.surface.windowDetachCount == 0,
              "there=\(buttonThere) zoomed=\(zoomedByButton) saysSo=\(saysSo) back=\(unzoomedByButton) \(state())")
        _ = await wait(3) { ws.groups.flatMap(\.tabs).count == 1 && window.firstResponder === a.surface && TerminalSurfaceView.pendingFrees == 0 }
        type("clear\r", in: window)
    }

    /// Builds an arrangement worth restoring in `ws` and saves it for the runner's second launch
    /// (`runRestored` checks exactly this). Left group: `t` in "sub dir", then a tab in "gone dir"
    /// (selected). Right group: a plain tab (selected, with the keyboard), then one named "agent".
    /// Divider at 30 %.
    func saveArrangement(app: AppDelegate, ws: WorkspaceController, first t: Tab, folder: URL) async {
        let window = app.window!, store = app.store!
        for sub in ["sub dir", "gone dir"] {
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        type("cd 'sub dir'\r", in: window)
        let followed = await wait(4) { t.directory?.hasSuffix("/sub dir") == true }
        check("the app follows the shell into another folder", followed, t.directory ?? "not reported")

        // Three more tabs, each waited for and recorded before the next key goes out.
        func open(_ key: Character, _ name: String, _ ready: @escaping () -> Bool) async -> Tab? {
            let before = ws.focusedTab
            command(key, in: window)
            guard await wait(3, { ready() && ws.focusedTab !== before }), let tab = ws.focusedTab else { return nil }
            _ = await prompt(tab)
            _ = await shellPID(name, in: window)
            return tab
        }
        guard let w = await open("t", "gone", { ws.groups[0].tabs.count == 2 }) else { return }
        type("cd 'gone dir'\r", in: window)
        _ = await wait(4) { w.directory?.hasSuffix("/gone dir") == true }
        guard let u = await open("d", "right-1", { ws.groups.count == 2 }),
              let v = await open("t", "right-2", { ws.groups.count == 2 && ws.groups[1].tabs.count == 2 }) else { return }

        // Rename the way a user does: double-click the tab, type the name, Return.
        if let item = tabItem(v, ws) { click(at: NSPoint(x: item.bounds.midX, y: item.bounds.midY), of: item, in: window, count: 2) }
        try? await Task.sleep(for: .milliseconds(300))
        type("agent\r", in: window)
        let renamed = await wait(3) { v.displayTitle == "agent" && window.firstResponder === v.surface }
        check("double-clicking a tab renames it, and Return gives the keyboard back to its terminal", renamed,
              "name=\(v.displayTitle) keyboardBack=\(window.firstResponder === v.surface)")
        if !renamed { ws.rename(v, to: "agent"); ws.focus(v) } // the second launch still gets its fixture

        // A remote tab (third in the right group): the ssh line is typed into its shell and run.
        let sshArgs = dir.appendingPathComponent("ssh-args.txt")
        let remote = ws.addSSHTab("tester@host.invalid")
        if let remote { _ = await prompt(remote) }
        let ran = await wait(6) { FileManager.default.fileExists(atPath: sshArgs.path) }
        try? await Task.sleep(for: .milliseconds(150))
        let args = (try? String(contentsOf: sshArgs, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Its pane's header names the host, not a branch of the folder its shell started in.
        let remoteChip = remote.flatMap { ws.group(of: $0) }.flatMap { ws.view(for: $0) }.flatMap { Self.views(TabStripView.self, in: $0).first }?.chipText ?? "no header"
        // A status frame is not a title: in the phase where the next title would end the host's
        // name, one leaves the phase and the name shown as they were.
        let phase = remote?.sshTitlePhase
        remote?.sshTitlePhase = 1
        let named = remote?.displayTitle
        remote?.surface.onEvent?(.title("termspace;1;c=5"))
        let frameKept = remote?.remoteStatus == ClaudeStatus(contextUsedPercent: 5) && remote?.sshTitlePhase == 1 && remote?.displayTitle == named
        remote?.surface.onEvent?(.title("termspace;1;end"))
        if let phase { remote?.sshTitlePhase = phase }
        check("a remote tab runs ssh for its host, with a TERM every server knows and the variable that switches the plugin on there",
              remote != nil && ran && args == "-- tester@host.invalid TERM=xterm-256color LC_TERMSPACE=1" && remote?.ssh == "tester@host.invalid" && ws.groups[1].tabs.count == 3
                && remoteChip == ws.name + " • tester@host.invalid" && frameKept,
              "ran=\(ran) args=\(args ?? "-") chip=\(remoteChip) frameKept=\(frameKept)")
        if remote != nil { _ = await shellPID("remote", in: window) }
        // No prompt reported in time (as in a shell without integration): nothing is typed, the
        // tab becomes a plain local tab, and a note says so.
        try? FileManager.default.removeItem(at: sshArgs)
        WorkspaceController.promptWait = .milliseconds(1)
        let silent = ws.addSSHTab("tester@host.invalid")
        WorkspaceController.promptWait = .seconds(10)
        if let silent { _ = await prompt(silent); _ = await shellPID("remote-silent", in: window) }
        try? await Task.sleep(for: .milliseconds(1500))
        check("a remote tab that sees no prompt in time types nothing, becomes a local tab and says so",
              silent != nil && silent?.ssh == nil && silent?.pendingInput == nil && !FileManager.default.fileExists(atPath: sshArgs.path)
                && app.toasts.toasts.contains { $0.tabID == silent?.id && $0.title.hasPrefix("Not connected") },
              "ssh=\(silent?.ssh ?? "nil") ran=\(FileManager.default.fileExists(atPath: sshArgs.path)) toasts=\(app.toasts.toasts.map(\.title))")
        // The same for a restored tab (typed, not run): it keeps its host for the next launch, but
        // in this session it must not be labelled with a server it is not on.
        var hostInBar = false
        if let silent {
            silent.ssh = "tester@host.invalid"
            ws.focus(silent) // the status bar names the host of the tab with the keyboard
            hostInBar = await wait(3) { app.content.statusBar.plain.hasSuffix("tester@host.invalid") }
            WorkspaceController.promptWait = .milliseconds(1)
            ws.typeAtFirstPrompt((text: "echo NEVER", run: false), in: silent, host: "tester@host.invalid")
            WorkspaceController.promptWait = .seconds(10)
            try? await Task.sleep(for: .milliseconds(400))
        }
        check("a restored remote tab that sees no prompt keeps its host for next time but shows as a local tab now",
              silent?.ssh == "tester@host.invalid" && silent?.showsAsRemote == false && silent?.displayTitle != "tester@host.invalid"
                && silent?.pendingInput == nil && ws.saved.root.remoteHosts.filter { $0 == "tester@host.invalid" }.count == 2
                && hostInBar && !app.content.statusBar.plain.contains("tester@host.invalid"),
              "ssh=\(silent?.ssh ?? "nil") shows=\(silent?.showsAsRemote == true) name=\(silent?.displayTitle ?? "-") bar: \(hostInBar)→\(app.content.statusBar.plain)")
        // That local shell then runs an AI session: saved as a local tab with it. A resume line
        // that sees no prompt either keeps its session for the next launch, a finished command too.
        var aiSaved = false, aiKept = false, hostBack = false
        if let silent {
            let session = SavedAISession(tool: .claude, id: ClaudeSessions.fixtureSession, directory: folder.path, config: nil)
            (silent.ai, silent.aiOffered) = (session, true)
            aiSaved = savedAIs(SavedLayout(workspaces: [ws.saved])) == [session] && ws.saved.root.remoteHosts.filter { $0 == "tester@host.invalid" }.count == 1
            WorkspaceController.promptWait = .milliseconds(1)
            ws.typeAtFirstPrompt((text: "echo NEVER", run: false), in: silent)
            WorkspaceController.promptWait = .seconds(10)
            try? await Task.sleep(for: .milliseconds(400))
            silent.surface.onEvent?(.commandFinished)
            aiKept = silent.ai == session && silent.pendingInput == nil
            silent.ai = nil
            hostBack = ws.saved.root.remoteHosts.filter { $0 == "tester@host.invalid" }.count == 2
        }
        check("a remote tab that came back as a local shell is saved as that local tab while it runs an AI session; a resume line that sees no prompt keeps the session",
              aiSaved && aiKept && hostBack, "saved as local with it=\(aiSaved) kept after the timeout and a finished command=\(aiKept) host saved again after=\(hostBack)")
        if let silent { app.toasts.dismiss(tabID: silent.id); ws.close(silent, force: true); ws.focus(remote ?? v) }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }

        let tabsBefore = ws.groups.flatMap(\.tabs).count
        let refused = ["", "-oProxyCommand=evil", "host; rm -rf ~", "a b", "$(id)", "it's", "user@[::1]"].allSatisfy { ws.addSSHTab($0) == nil }
        let accepted = ["atlas", "admin@10.0.0.2", "user@fe80::1%en0", "build-1.example.com"].allSatisfy(SSH.isValid)
        check("only a plain host name is accepted for a remote tab", refused && accepted && ws.groups.flatMap(\.tabs).count == tabsBefore,
              "refused=\(refused) accepted=\(accepted)")
        let hosts = SSH.hosts(inConfig: "Host atlas\n  HostName 10.0.0.2\nHost *.internal !bad gw\n# Host commented\nhost=eq\nHostName nothost\n")
        check("host aliases are read from an ssh config, without patterns", hosts == ["atlas", "gw", "eq"], "\(hosts)")

        // Rename… from the menu of a tab that is not showing (`t`; `w` is in front of it), ended
        // with Return: that tab must come to the front, never a keyboard in a hidden terminal.
        tabItem(t, ws)?.beginRename()
        try? await Task.sleep(for: .milliseconds(300))
        type("notes\r", in: window)
        let shown = await wait(3) { t.displayTitle == "notes" && ws.groups[0].selected === t && window.firstResponder === t.surface && !t.surface.isHidden }
        check("renaming a background tab from its menu brings it to the front with the keyboard", shown,
              "name=\(t.displayTitle) selected=\(ws.groups[0].selected === t) keyboard=\(window.firstResponder === t.surface) hidden=\(t.surface.isHidden)")
        // After a rename the tab's label must still pass clicks on to the tab.
        click(tabItem(w, ws), in: window)
        _ = await wait(3) { ws.groups[0].selected === w && window.firstResponder === w.surface }
        click(tabItem(t, ws), in: window)
        let clickable = await wait(3) { ws.groups[0].selected === t && window.firstResponder === t.surface }
        check("a renamed tab still selects with a click", clickable)
        click(tabItem(w, ws), in: window) // back to the arrangement the second launch expects
        _ = await wait(3) { ws.groups[0].selected === w && window.firstResponder === w.surface }

        click(tabItem(u, ws), in: window)
        _ = await wait(3) { ws.focusedTab === u && window.firstResponder === u.surface }
        post(30, chars: "}", flags: [.command, .shift], in: window) // Cmd+Shift+]
        let next = await wait(3) { ws.focusedTab === v && window.firstResponder === v.surface }
        post(33, chars: "{", flags: [.command, .shift], in: window) // Cmd+Shift+[
        let previous = await wait(3) { ws.focusedTab === u && window.firstResponder === u.surface }
        check("Cmd+Shift+] and Cmd+Shift+[ go to the next and the previous tab", next && previous, "next=\(next) previous=\(previous)")
        if let container = ws.rootView.subviews.first as? SplitContainer {
            container.split.ratio = 0.3
            container.needsLayout = true
            window.layoutIfNeeded()
        }

        // A second window, by ⇧⌘N in the first: it is in front, with one workspace and one shell
        // in the home folder, and the first window is as it was.
        let names = store.all.map(\.name), shapes = store.all.map { $0.groups.map(\.tabs.count) }
        await bringToFront(app.windows[0], app: app)
        post(45, chars: "N", flags: [.command, .shift], in: window) // Shift+Cmd+N
        let opened = await wait(3) { app.windows.count == 2 }
        let second = opened ? app.windows[1] : nil
        var homeThere: String?
        if let second, let tab = second.workspace.focusedTab {
            _ = await prompt(tab)
            _ = await shellPID("window-2", of: tab)
            homeThere = await runInShell("pwd -P > '\(dir.path)/cwd-window-2.txt'", expecting: "cwd-window-2.txt", of: tab)
        }
        let home = realpath(NSHomeDirectory(), nil).map { p in defer { free(p) }; return String(cString: p) }
        check("Shift+Cmd+N opens a second window in front, with one workspace and one shell in the home folder; the first window is unchanged",
              app.front === second && second?.store.all.map(\.name) == ["Workspace 1"] && second?.workspace.groups.map(\.tabs.count) == [1]
                && homeThere != nil && homeThere == home && store.all.map(\.name) == names && store.all.map { $0.groups.map(\.tabs.count) } == shapes
                && second?.store.newWorkspaceLayout == .pane, // window 1's default, copied
              "windows=\(app.windows.count) front is the new one=\(app.front === second) workspaces there \(second?.store.all.map(\.name) ?? []) cwd=\(homeThere ?? "-") first window \(store.all.map(\.name))")
        // Window 2 as the next launch gets it: one workspace, "second window", of two panes; the
        // left one's first tab (`w2a`) in this folder; a frame of its own.
        if let second {
            second.store.rename(second.workspace, to: "second window")
            command("d", in: second.window)
            if await wait(3, { second.workspace.groups.count == 2 }), let right = second.workspace.focusedTab {
                _ = await prompt(right)
                _ = await shellPID("window-2-right", of: right)
            }
            if let w2a = second.workspace.groups.first?.tabs.first {
                second.workspace.selectTab(w2a)
                _ = await wait(3) { second.window.firstResponder === w2a.surface }
                w2a.surface.type("cd '\(folder.path)'", run: true)
                _ = await wait(4) { w2a.directory?.hasSuffix("/project folder") == true }
            }
            // On the screen with the menu bar, so a second display does not decide where it goes (that
            // is checked by hand). As big as window 1, so a long line still fits a pane at the next
            // launch's larger font.
            let visible = NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
            second.window.setFrame(NSRect(x: visible.minX + 40, y: visible.minY + 40, width: min(1200, visible.width - 80), height: min(760, visible.height - 80)), display: true)
        }
        await bringToFront(app.windows[0], app: app) // the keys below are for window 1

        // Claude Code in `v` ("agent", behind `u`) and Codex in a new tab of window 2, behind `w2a`:
        // both are found and saved, not only a tab in front, nor only the front window's. Stand-ins write the files
        // those programs write and wait; no real claude or codex ever runs. The keyboard stays in `u`.
        let aiChecks = AIResume.selfCheck(in: dir)
        // A bare name in a test shell finds a stub (`installAIStubs`), never the user's own program.
        let which = await runInShell("command -v claude codex > '\(dir.path)/which-ai.txt'", expecting: "which-ai.txt", in: window)
        let stubbed = which == ["claude", "codex"].map { "\(dir.path)/no-real-ai/\($0)" }.joined(separator: "\n")
        check("AI resume: lines, validation and the keep rule hold their own checks, the typed line runs only the resume in sh, bash and zsh, and a test shell's claude and codex are stubs",
              aiChecks.isEmpty && stubbed, aiChecks.joined(separator: "; ") + " which=\(which ?? "-")")
        let fm = FileManager.default, q = AIResume.shellQuoted
        let claudeConfig = dir.appendingPathComponent("claude config", isDirectory: true), aiFolder = folder.appendingPathComponent("it's ai").path
        let transcript = ClaudeSessions.transcript(id: ClaudeSessions.fixtureSession, directory: aiFolder, in: claudeConfig)
        for made in [transcript.deletingLastPathComponent().path, claudeConfig.appendingPathComponent("sessions").path, aiFolder] {
            try? fm.createDirectory(atPath: made, withIntermediateDirectories: true)
        }
        try? Data("{}\n".utf8).write(to: transcript)
        let fakeSession = dir.appendingPathComponent("fake-claude-session")
        try? Data(#"""
            # A running Claude Code, as the app sees one: the file it keeps for its process, then it waits.
            printf '{"pid":%s,"sessionId":"%s","cwd":"%s","startedAt":%s000}' "$$" "\#(ClaudeSessions.fixtureSession)" "$2" "$(date +%s)" > "$1/sessions/$$.json"
            read x

            """#.utf8).write(to: fakeSession)
        let codexHome = dir.appendingPathComponent("codex home", isDirectory: true)
        let rollout = codexHome.appendingPathComponent("sessions/2026/11/12/rollout-2026-11-12T10-00-00-\(CodexSessions.fixtureSession).jsonl")
        try? fm.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data((CodexSessions.fixtureRow(0, "session_meta", #"{"id":"\#(CodexSessions.fixtureSession)","cwd":"\#(folder.path)","source":"cli"}"#) + "\n").utf8).write(to: rollout)
        let ws1 = store.all[0]
        app.claudeFolders = [claudeConfig]
        v.surface.type("sh \(q(fakeSession.path)) \(q(claudeConfig.path)) \(q(aiFolder))", run: true)
        let w2ws = second?.workspace ?? ws1, w2a = w2ws.groups[0].tabs.first
        let codexTab = w2ws.addTab(to: w2ws.groups[0]) // `w2codex`
        if let w2a { w2ws.selectTab(w2a) } // so the second launch types into the same tab
        if let codexTab {
            _ = await wait(8) { codexTab.directory != nil }
            _ = await shellPID("codex-tab", of: codexTab)
            codexTab.surface.type("sh -c 'exec 3>>\"$0\"; read x' \(q(rollout.path))", run: true)
        }
        let claudeWant = SavedAISession(tool: .claude, id: ClaudeSessions.fixtureSession, directory: aiFolder, config: claudeConfig.path)
        // With the Codex half switched off (`AIResume.resumesCodex`), the Codex tab keeps nothing.
        let codexWant = AIResume.resumesCodex ? SavedAISession(tool: .codex, id: CodexSessions.fixtureSession, directory: folder.path, config: codexHome.path) : nil
        v.aiOffered = true // as if restored: a look that finds the session running ends the offer
        let end = Date().addingTimeInterval(2.5)
        repeat {
            await app.scanAISessions()
            if v.ai == claudeWant && codexTab?.ai == codexWant { break }
            try? await Task.sleep(for: .milliseconds(200))
        } while Date() < end
        let remoteTab = ws.groups[1].tabs.first { $0.ssh != nil }
        // A look that misses a session still running in the same job (here: its folder not known
        // for a moment) keeps it.
        let foundClaude = v.ai == claudeWant, folders = app.claudeFolders
        app.claudeFolders = []
        await app.scanAISessions()
        let keptOnMiss = v.ai == claudeWant
        // And once the process it was found in has left the job (here: launchd's pid, never in a
        // tab's job), with no finished command to say so, a look that misses it drops it.
        let process = v.aiProcess
        v.aiProcess = 1
        await app.scanAISessions()
        let droppedOnceGone = v.ai == nil
        (v.ai, v.aiProcess) = (claudeWant, process)
        app.claudeFolders = folders
        // The same process starts a new conversation (/clear) with no transcript yet: the one it
        // left is not kept.
        var droppedOnNew = false
        if let process {
            let file = claudeConfig.appendingPathComponent("sessions/\(process).json"), was = try? String(contentsOf: file, encoding: .utf8)
            try? was?.replacingOccurrences(of: ClaudeSessions.fixtureSession, with: "22222222-3333-4444-5555-666666666666").write(to: file, atomically: true, encoding: .utf8)
            await app.scanAISessions()
            droppedOnNew = was != nil && v.ai == nil
            try? was?.write(to: file, atomically: true, encoding: .utf8)
            (v.ai, v.aiProcess) = (claudeWant, process)
        }
        check("the AI session in every tab is found and saved with it, not only the focused tab's, and a look that misses it while it runs keeps it",
              foundClaude && keptOnMiss && droppedOnceGone && droppedOnNew && codexTab?.ai == codexWant && u.ai == nil && remoteTab != nil && remoteTab?.ai == nil
                && savedAIs(app.savedLayout!) == [claudeWant, codexWant].compactMap { $0 } && ws.focusedTab === u && !v.aiOffered,
              "offered=\(v.aiOffered) claude=\(v.ai.map { "\($0)" } ?? "nil") kept on a miss=\(keptOnMiss) dropped once its process left=\(droppedOnceGone) dropped on a new conversation=\(droppedOnNew) codex=\(codexTab?.ai.map { "\($0)" } ?? "nil") u=\(u.ai != nil) remote=\(remoteTab?.ai != nil) saved=\(savedAIs(app.savedLayout!).count)")

        // Saved with window 2 in front, as it was opened last.
        if let second { await bringToFront(second, app: app) }
        // Workspace colours for the next launch, set through the stores as the menu does: "project
        // folder" its own red, "second window" its own green. And window 1's two workspaces one
        // sidebar group, "fixture group", blue and folded, made in this order so the list stays
        // ["Workspace 1", "project folder"], "project folder" last and on screen.
        store.setColor(.red, of: ws)
        if let second { second.store.setColor(.green, of: second.workspace) }
        let fixtureGroup = store.move(store.all[0], .newGroup)
        if let fixtureGroup {
            store.rename(fixtureGroup, to: "fixture group")
            store.move(ws, .into(fixtureGroup.id))
            store.setColor(.blue, of: fixtureGroup)
            store.setCollapsed(true, of: fixtureGroup)
        }
        // Window 2's default layout for new workspaces, Grid of four, for the next launch to read back.
        let grid = PaneLayout.presets[4].layout
        second?.store.newWorkspaceLayout = grid
        let file = dir.appendingPathComponent("layout-fixture.json")
        LayoutFile.save(app.savedLayout!, to: file)
        let reread = LayoutFile.load(file)
        // A colour from a row's menu goes to that row's workspace, not to the one on screen:
        // "Workspace 1"'s own Pink, then its None (the file is written; both run before the check,
        // which compares with the arrangement as it is now).
        let firstRows = app.windows[0].sidebar!
        let pickColour = { (title: String) in
            let view = firstRows.rootView
            view.perform(view.menu(of: store.all[0].id).first { $0.title == "Colour" }?.children.first { $0.title == title }?.command)
        }
        pickColour("Pink")
        let aimedAt = store.all.map(\.color), aimedRows = firstRows.rootView.items.map(\.color)
        let aimed = aimedAt == [.pink, .red] && aimedRows == [.pink, .red]
        pickColour("Same as Group") // its None: it is in the fixture's group
        let fixtureSaved = SavedSidebarGroup(id: 0, name: "fixture group", color: .blue, collapsed: true)
        check("the arrangement is saved and reads back the same",
              reread != nil && reread == app.savedLayout && reread?.windows.count == 2 && reread?.workspaces.count == 2 && reread?.current == 1 && reread?.frontWindow == 1
                && reread?.workspaces.last?.color == .red && aimed && reread?.workspaces.map(\.sidebarGroup) == [fixtureSaved, fixtureSaved]
                && reread?.otherWindows?.first?.newWorkspaceLayout == grid,
              "windows=\(reread?.windows.count ?? -1) workspaces=\(reread?.workspaces.count ?? -1) current=\(reread?.current ?? -1) front=\(reread?.frontWindow ?? -1) colour=\(reread?.workspaces.last?.color?.title ?? "none")"
                + " Workspace 1's Pink went to \(aimedAt.map { $0?.title ?? "none" }) rows \(aimedRows.map { $0?.title ?? "none" }) groups \(reread?.workspaces.map { $0.sidebarGroup.map { "\($0.id) \($0.name) \($0.color?.title ?? "none")" } ?? "none" } ?? [])")
        // Taken back: the file is written, and the rest of this launch runs on workspaces without
        // colours or groups, and window 2 opens one pane again.
        store.setColor(nil, of: ws)
        if let second { second.store.setColor(nil, of: second.workspace) }
        second?.store.newWorkspaceLayout = .pane
        if let fixtureGroup { store.ungroup(fixtureGroup) }
        // One saved folder disappears before the next launch.
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("gone dir"))

        // A finished command while a resume line still waits to be typed (fish reports one at its
        // first prompt) clears nothing. Then Return ends both stand-ins: the sessions are over and
        // not kept. The Codex tab goes, so the first workspace has only its first tab again.
        let pending = v.pendingInput
        v.pendingInput = (text: "", run: false)
        v.surface.onEvent?(.commandFinished)
        let keptWhileWaiting = v.ai == claudeWant
        v.pendingInput = pending
        v.surface.type("", run: true)
        codexTab?.surface.type("", run: true)
        let ended = await wait(2.5) { v.ai == nil && codexTab?.ai == nil }
        let left = savedAIs(app.savedLayout!)
        if let codexTab { w2ws.close(codexTab, force: true) }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        app.claudeFolders = []
        check("a session that ended is not kept", keptWhileWaiting && ended && left.isEmpty && ws1.groups.flatMap(\.tabs).count == 1 && w2ws.groups.map(\.tabs.count) == [1, 1],
              "keptWhileALineWaits=\(keptWhileWaiting) ended=\(ended) stillSaved=\(left.count) firstWorkspaceTabs=\(ws1.groups.flatMap(\.tabs).count) window 2 \(w2ws.groups.map(\.tabs.count))")
        await runWindows(app: app)
    }

    /// `runWindows`' checks of two open windows, up to the one that closes window 2 (names[0...4], 6),
    /// with window 2 left in front, a job running in its first tab. Returns window 2's shells.
    private func windowChecks(app: AppDelegate, w1: TerminalWindow, w2: TerminalWindow, names: [String]) async -> [pid_t] {
        let tabs = { (w: TerminalWindow) in w.store.all.reduce(0) { $0 + $1.groups.flatMap(\.tabs).count } }
        var pids: [pid_t] = []
        // Layout of the new window, and each sidebar's own list.
        w2.window.layoutIfNeeded()
        let c = w2.content!
        let laidOut = c.titleBar.frame.maxY == c.bounds.maxY && c.statusBar.frame.minY == 0 && c.paneArea.frame.width > 0 && c.paneArea.frame.height > 0
        let listed = { (w: TerminalWindow) in w.sidebar.rootView.items.map(\.id) }
        check(names[0], laidOut && listed(w1) == w1.store.all.map(\.id) && listed(w2) == w2.store.all.map(\.id) && Set(listed(w1)).isDisjoint(with: listed(w2)),
              "title bar top \(c.titleBar.frame.maxY) of \(c.bounds.maxY), status bar at \(c.statusBar.frame.minY), panes \(c.paneArea.frame.size) sidebars \(listed(w1).count)/\(listed(w2).count)")

        // Keys go where they are posted, even with `front` on the other window (as no timer
        // or redraw may ever set it): the routing at dispatch picks the window.
        let (t1, t2) = (tabs(w1), tabs(w2))
        await bringToFront(w2, app: app)
        app.front = w1
        command("t", in: w2.window)
        let toSecond = await wait(3) { tabs(w2) == t2 + 1 } && tabs(w1) == t1 && app.front === w2
        if let tab = w2.workspace.focusedTab, toSecond { _ = await prompt(tab); w2.workspace.close(tab, force: true) }
        await bringToFront(w1, app: app)
        app.front = w2
        command("t", in: w1.window)
        let toFirst = await wait(3) { tabs(w1) == t1 + 1 } && tabs(w2) == t2 && app.front === w1
        if let tab = w1.workspace.focusedTab, toFirst { _ = await prompt(tab); w1.workspace.close(tab, force: true) }
        _ = await wait(3) { tabs(w1) == t1 && tabs(w2) == t2 && TerminalSurfaceView.pendingFrees == 0 }
        let menu = { (title: String) in NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == title } }
        let workspaceMenu = { menu("Workspace")?.items.filter { $0.action == #selector(AppDelegate.selectWorkspace(_:)) }.map(\.title) ?? [] }
        let windowMenu = { menu("Window")?.items.filter { $0.action == #selector(AppDelegate.selectWindow(_:)) }.map { "\($0.title)\($0.state == .on ? " ✓" : "")" } ?? [] }
        await bringToFront(w2, app: app)
        command("n", in: w2.window)
        let added = await wait(3) { w2.store.all.count == 2 }
        if added, let tab = w2.workspace.focusedTab { _ = await prompt(tab) }
        let menuOfSecond = workspaceMenu() == w2.store.all.map(\.name), windowsOfSecond = windowMenu() == ["1 · project folder", "2 · \(w2.workspace.name) ✓"]
        await bringToFront(w1, app: app)
        // A change in window 2 now (its workspace closing) leaves the Workspace menu to window 1.
        if added { w2.store.close(w2.workspace, force: true) }
        _ = await wait(3) { w2.store.all.count == 1 && TerminalSurfaceView.pendingFrees == 0 }
        let menuOfFirst = workspaceMenu() == w1.store.all.map(\.name), windowsOfFirst = windowMenu() == ["1 · project folder ✓", "2 · second window"]
        await bringToFront(w2, app: app)
        command("/", in: w2.window)
        let palette = await wait(3) { w2.palette.isOpen } && w2.palette.panel.parent === w2.window && !w1.palette.isOpen
        w2.palette.close()
        // A sheet's answer is for the window it is on, even with `front` moved to the other since:
        // a host that can't be used is explained on window 2.
        app.newRemoteConnection(nil)
        _ = await wait(3) { w2.window.attachedSheet != nil }
        let ask = w2.window.attachedSheet
        Self.views(NSComboBox.self, in: ask?.contentView).first?.stringValue = "-not a host"
        app.front = w1
        Self.buttons(in: ask?.contentView).first { $0.title == "Connect" }?.performClick(nil)
        let answeredThere = await wait(3) { w2.window.attachedSheet.map { $0 !== ask } == true } && w1.window.attachedSheet == nil
        for w in [w1, w2] { if let sheet = w.window.attachedSheet { Self.buttons(in: sheet.contentView).first?.performClick(nil) } }
        _ = await wait(3) { w1.window.attachedSheet == nil && w2.window.attachedSheet == nil }
        check(names[1], toSecond && toFirst && added && menuOfSecond && windowsOfSecond && menuOfFirst && windowsOfFirst && palette && answeredThere && w2.store.all.map(\.name) == ["second window"],
              "Cmd+T to window 2=\(toSecond) to window 1=\(toFirst) Cmd+N there=\(added) Workspace menu \(menuOfSecond)/\(menuOfFirst) Window menu \(windowMenu()) (\(windowsOfSecond)/\(windowsOfFirst)) palette=\(palette) sheet answered on its window=\(answeredThere)")

        // A notification from window 2's tab while window 1 is in front.
        await bringToFront(w1, app: app)
        let base = app.attentionCount
        if let tab = w2.workspace.focusedTab {
            tab.surface.onEvent?(.notification(title: "T", body: "B"))
            let marked = await wait(3) { tab.attention == .notification }
            let toastThere = w2.toasts.toasts.contains { $0.tabID == tab.id } && !w1.toasts.toasts.contains { $0.tabID == tab.id }
            let counted = app.attentionCount == base + 1 && [w1, w2].allSatisfy { $0.content.statusBar.state.attention == base + 1 }
            let unwatched = !w2.workspace.isWatching(tab)
            // A click on its toast goes there: window 2 comes forward, and the tab is looked at.
            w2.toasts.onActivate(tab.id)
            let wentThere = await wait(3) { app.front === w2 && tab.attention == .none && app.attentionCount == base }
            check(names[2], marked && toastThere && counted && unwatched && wentThere,
                  "marked=\(marked) toast in window 2 only=\(toastThere) count \(app.attentionCount) bars \(w1.content.statusBar.state.attention)/\(w2.content.statusBar.state.attention) want \(base + 1) watched=\(!unwatched) toast click went there=\(wentThere)")
            w2.toasts.dismiss(tabID: tab.id)
        } else {
            check(names[2], false, "no tab in window 2")
        }

        // A setting changed while window 1 is in front.
        await bringToFront(w1, app: app)
        app.settingsWindow.apply { $0.appTheme = .violet }
        app.applySettings()
        let violet = Palette.current
        let hex = { (c: NSColor?) in c.flatMap(ThemeColor.init)?.hex ?? "-" }
        // The window, its content's own layer and its status bar, each as now drawn.
        let drawn = { (w: TerminalWindow) in
            [hex(w.window.backgroundColor), hex(w.content.layer?.backgroundColor.flatMap(NSColor.init(cgColor:))), w.content.statusBar.state.chrome == Palette.current ? "bar" : "old bar"]
        }
        let want = [hex(Palette.window), hex(Palette.window), "bar"]
        let inViolet = [w1, w2].map(drawn)
        app.settingsWindow.apply { $0.appTheme = .frost }
        app.applySettings()
        let want2 = [hex(Palette.window), hex(Palette.window), "bar"], inFrost = [w1, w2].map(drawn)
        check(names[3], inViolet == [want, want] && inFrost == [want2, want2] && violet != Palette.current && want != want2,
              "violet: \(inViolet) want \(want); frost: \(inFrost) want \(want2)")

        // A drag between windows is refused (before window 2 goes).
        let strip = w1.workspace.groups.first.flatMap { w1.workspace.view(for: $0) }.flatMap { Self.views(TabStripView.self, in: $0).first }
        let own = w1.workspace.groups.first?.tabs.first?.id, foreign = w2.workspace.focusedTab?.id
        check(names[4], strip != nil && own.map { strip!.accepts(id: $0) } == true && foreign.map { strip!.accepts(id: $0) } == false,
              "strip=\(strip != nil) own=\(own.map { strip?.accepts(id: $0) == true } ?? false) foreign=\(foreign.map { strip?.accepts(id: $0) == true } ?? true)")

        await moveCheck(app: app, w1: w1, w2: w2, name: names[6])

        // The shells window 2 has, and a job in one of them.
        for (i, tab) in w2.workspace.groups.flatMap(\.tabs).enumerated() {
            if let pid = await shellPID("window-2-close-\(i)", of: tab).flatMap({ pid_t($0) }) { pids.append(pid) }
        }
        w2.workspace.groups.first?.tabs.first?.surface.type("sleep 60", run: true)
        _ = await wait(3) { w2.workspace.groups.first?.tabs.first?.surface.needsConfirmClose == true }
        await bringToFront(w2, app: app)
        return pids
    }

    /// Move Workspace to New Window (design 5.2 check 7), from window 2 with one workspace: this
    /// is also the plan's gate for a live terminal moving to another window. Typing goes through
    /// the tab's own terminal, as in the other window checks; a --front run also presses real
    /// keys, which reach the terminal only as the new window's first responder. Takes back all it
    /// adds: the new window closes, and window 2 and the saved arrangement are as they were.
    private func moveCheck(app: AppDelegate, w1: TerminalWindow, w2: TerminalWindow, name: String) async {
        let d = dir.path, frontRun = ProcessInfo.processInfo.environment["TERMSPACE_FRONT"] != nil
        await bringToFront(w2, app: app)
        let before = app.savedLayout, windowsBefore = app.windows.count
        let shape = { (w: TerminalWindow) in w.store.all.map { "\($0.name) \($0.groups.map(\.tabs.count))" } }, shape2 = shape(w2)
        guard let item = Self.menuItem("workspace.moveToNewWindow") else { check(name, false, "no menu item"); return }
        command("n", in: w2.window)
        guard await wait(3, { w2.store.all.count == 2 }), let moved = Optional(w2.store.current), let other = moved.focusedTab else {
            check(name, false, "Cmd+N opened no second workspace in window 2: \(shape(w2))"); return
        }
        // A second tab, so one of the moving workspace's tabs can wait unseen: the new window's
        // arrival must not leave a window's count of what waits without it.
        command("t", in: w2.window)
        guard await wait(3, { moved.groups.flatMap(\.tabs).count == 2 }), let tab = moved.focusedTab, tab !== other else {
            check(name, false, "Cmd+T opened no second tab in the new workspace: \(shape(w2))"); return
        }
        _ = await wait(3) { tab.surface.visibleText().contains("%") }
        let pid = await shellPID("moved", of: tab)
        // It is in a sidebar group with window 2's other workspace, blue, and has its own pink. Made
        // through the store, with no name field: a menu's Group with would open the group's field
        // and take it from the one opened on the workspace below.
        let group = w2.store.move(moved, .with(0))
        if let group { w2.store.setColor(.blue, of: group) }
        w2.store.setColor(.pink, of: moved)
        // Asked of the window the last key went to (window 2, now with two workspaces).
        let onWithTwo = app.validateMenuItem(item)
        // In the Workspace and Window menus, and once in the palette.
        let inWindowMenu = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Window" }?.items.contains { $0.identifier == item.identifier } == true
        let listedOnce = inWindowMenu && app.paletteCommands().filter { $0.title == item.title }.count == 1
        // The tab not in front sends a notification: marked, and its toast in window 2.
        other.surface.onEvent?(.notification(title: "W", body: "B"))
        let waiting = await wait(3) { other.attention == .notification && w2.toasts.toasts.contains { $0.tabID == other.id } }
        w2.inspector.rootView.pin() // the inspector stays on this tab: after the move it must let go
        let pinned = w2.pinnedTabID == tab.id
        let detaches = tab.surface.windowDetachCount, tabCount = app.allTabs.count, preMove = tab.surface.snapshot()
        // Its name is being typed in window 2's sidebar when it moves: the move keeps what was typed.
        w2.sidebar.beginRename(moved.id)
        type("Kept", in: w2.window)
        let naming = await wait(3) { w2.sidebar.renaming == moved.id && w2.sidebar.nameField.stringValue == "Kept" }
        // The moment it has left window 2, before the new window takes it.
        var atDetach: [String: Bool] = [:]
        app.testMoveProbe = { from, ws in
            let responder = from.window.firstResponder as? NSView
            atDetach = ["it": ws === moved, "out of window 2's list": from === w2 && !from.store.all.contains { $0 === ws }, "hidden": !ws.isShown,
                        "reports nowhere": ws.onEmpty == nil && ws.onLayoutChange == nil && ws.onAttentionChange == nil && ws.onActivityChange == nil
                            && ws.onTabClosed == nil && ws.onCommandFinished == nil && ws.onStatusChange == nil && ws.onNotification == nil,
                        "window 2's keyboard not in it": !(responder?.isDescendant(of: ws.rootView) ?? false)]
        }
        // A default of its own for the move (every window holds one pane otherwise), so a copy
        // taken from another window would show.
        w2.store.newWorkspaceLayout = PaneLayout.presets[2].layout
        app.runAction(item)
        app.testMoveProbe = nil
        // Straight after, before any timer: every bar counts the waiting tab, and its toast left window 2.
        let counted = app.windows.allSatisfy { $0.content.statusBar.state.attention == app.attentionCount } && other.attention == .notification
        let bars = app.windows.map { "\($0.content.statusBar.state.attention)" }.joined(separator: "/") + " want \(app.attentionCount)"
        let toastLeft = !w2.toasts.toasts.contains { $0.tabID == other.id }
        let w3 = app.windows.count == windowsBefore + 1 ? app.windows.last : nil
        // With a copy of window 2's default layout (Stacked for this step; one pane again after it,
        // as ⇧⌘N copied it from window 1).
        let alone = w3.map { $0.store.all.count == 1 && $0.store.current === moved && $0.store.restoredTabs == 0 && $0 === app.front
            && $0.store.newWorkspaceLayout != nil && $0.store.newWorkspaceLayout == w2.store.newWorkspaceLayout } ?? false
        w2.store.newWorkspaceLayout = .pane
        let inWindow3 = tab.surface.window === w3?.window, detachedSince = tab.surface.windowDetachCount - detaches, sameViews = inWindow3 && detachedSince == 0
        let noNewShell = app.allTabs.count == tabCount && app.allTabs.filter { $0 === tab }.count == 1 && app.window(holding: tab.id) === w3
        let keyboard = await wait(3) { w3?.window.firstResponder === tab.surface }
        let w2Back = shape(w2) == shape2 && w2.window.firstResponder === w2.workspace.focusedTab?.surface && w2.pinnedTabID == nil && w2.inspectedTab !== tab
            && !w2.sidebar.rootView.items.contains { $0.id == moved.id }
        let w3Lists = w3.map { $0.sidebar.rootView.items.map(\.id) == [moved.id] } ?? false
        // Window 2's group stays there: in window 3 it is in none, and shows only its own colour.
        let w3Item = w3?.sidebar.rootView.items.first
        let leftGroup = group != nil && moved.sidebarGroup == nil && w3Item?.group == nil && w3Item?.color == .pink
            && w3Item.flatMap { SidebarView.shownColor(of: $0) } == .pink && w2.store.all.first?.sidebarGroup === group
        let nameKept = naming && moved.name == "Kept" && w3?.sidebar.rootView.items.first?.name == "Kept" && w2.sidebar.renaming == nil && w2.sidebar.nameField.isHidden
        let strip = moved.groups.first.flatMap { moved.view(for: $0) }.flatMap { Self.views(TabStripView.self, in: $0).first }
        let ownThere = strip?.accepts(id: tab.id) == true && moved.isWatching(tab)
        // Window 3's only workspace can't move again; nor can it leave a window it is not in. The
        // menu item is asked of the routed window: window 2 by the last posted key in a default
        // run, window 3 (the key window) in a --front run, each with one workspace now.
        let offAlone = !app.validateMenuItem(item) && w3?.store.detach(moved) == nil && w2.store.detach(moved) == nil && moved.isShown && w3?.store.all.count == 1
        let pidAfter = await shellPID("moved-after", of: tab)
        // Real keys, in a --front run, go to the key window's first responder: the moved shell writes its own pid.
        var keys = "not pressed (default run)"
        if frontRun, let w3 {
            await bringToFront(w3, app: app)
            let typed = await runInShell("echo KEYS_$$ > '\(d)/moved-keys.txt'", expecting: "moved-keys.txt", in: w3.window)
            keys = pid != nil && typed == "KEYS_\(pid!)" && w3.window.isKeyWindow && w3.window.firstResponder === tab.surface ? "ok" : "failed: \(typed ?? "no file") key=\(w3.window.isKeyWindow)"
        }
        let typed = await runInShell("echo MOVED_$((6*7)) > '\(d)/moved.txt'", expecting: "moved.txt", of: tab)
        let wantWidth = Int(tab.surface.convertToBacking(tab.surface.bounds).width)
        let drawn = await wait(3) {
            let f = tab.surface.snapshot()
            return f?.width == wantWidth && !Self.sameImage(f, preMove) && Self.inkRatio(f) > 0.0005
        }
        let frame = tab.surface.snapshot()
        // A notification there, while window 1 is in front: marked and told in window 3.
        await bringToFront(w1, app: app)
        tab.surface.onEvent?(.notification(title: "M", body: "B"))
        let marked = await wait(3) { tab.attention == .notification }
        let toldThere = (w3?.toasts.toasts.contains { $0.tabID == tab.id } ?? false) && !w2.toasts.toasts.contains { $0.tabID == tab.id } && !w1.toasts.toasts.contains { $0.tabID == tab.id }
        w3?.toasts.onActivate(tab.id)
        let lookedAt = await wait(3) { app.front === w3 && tab.attention == .none }
        // Window 3 closes as any window does, and takes its shell with it.
        w3?.window.performClose(nil)
        let closed = await wait(3) { app.windows.count == windowsBefore }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        let ended = await wait(3) { pid.flatMap { pid_t($0) }.map { kill($0, 0) != 0 } ?? false }
        await bringToFront(w2, app: app)
        if let group { w2.store.ungroup(group) }
        let asBefore = before != nil && app.savedLayout == before && shape(w2) == shape2
        let probe = atDetach.isEmpty ? "not called" : atDetach.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        check(name, onWithTwo && listedOnce && waiting && pinned && atDetach.count == 5 && atDetach.values.allSatisfy { $0 } && alone && counted && toastLeft && sameViews && noNewShell && keyboard && w2Back && w3Lists && leftGroup && nameKept && ownThere
                && offAlone && pid != nil && pidAfter == pid && (!frontRun || keys == "ok") && typed == "MOVED_42" && drawn && marked && toldThere && lookedAt && closed && ended && asBefore,
              "on with two=\(onWithTwo) in the Window menu and once in the palette=\(listedOnce) other tab waiting=\(waiting) pinned=\(pinned) at detach: \(probe); window 3 holds it alone=\(alone) bars count it=\(counted) (\(bars)) its toast left window 2=\(toastLeft) same views=\(sameViews) (in window 3=\(inWindow3) detaches \(detachedSince)) no new shell=\(noNewShell) keyboard in window 3=\(keyboard) "
                + "window 2 back=\(w2Back) \(shape(w2)) window 3 lists it=\(w3Lists) left its group=\(leftGroup) name typed at the move kept=\(nameKept) (\(moved.name)) its own strip and watched=\(ownThere) off alone=\(offAlone) pid \(pid ?? "-")→\(pidAfter ?? "-") keys \(keys) typed=\(typed ?? "-") "
                + "drawn=\(drawn) frame \(frame?.width ?? 0)px want \(wantWidth)px saved=\(save(frame, "moved-workspace.png")) marked=\(marked) told in window 3=\(toldThere) looked at=\(lookedAt) closed=\(closed) shell ended=\(ended) as before=\(asBefore)")
    }

    /// Several windows, after the fixture is saved: window 2 is as `saveArrangement` left it (one
    /// workspace, "second window", of two panes). Each check takes back what it adds; window 2
    /// closes last, and window 1 is in front again at the end.
    func runWindows(app: AppDelegate) async {
        let names = ["two windows each have their own title bar, status bar and terminals, and each sidebar lists only its own workspaces",
                     "a key goes to the window it was pressed in: Cmd+T, Cmd+N and Cmd+/ act there, and the Workspace and Window menus follow the window in front",
                     "a notification in a window behind marks its tab and shows its toast there, both windows count it, and a click on the toast goes there",
                     "a setting reaches every window",
                     "a tab of another window can't be dropped on a window's tab strip; one of its own can",
                     "closing a window with a job running asks first; Cancel keeps it, Close ends its shells and only that window, which leaves the saved arrangement; window 1 then works, and its own close button still means quit",
                     "Move Workspace to New Window moves the workspace on screen to a window of its own with the same shell, which still takes input and draws; nothing restarts, window 2 keeps the rest, and closing the new window leaves everything as it was"]
        guard app.windows.count == 2, let w1 = app.windows.first else { names.forEach { check($0, false, "no second window") }; return }
        weak var second = app.windows[1]
        let w2 = app.windows[1] // to call it after it closed
        let d = dir.path
        let pids = await windowChecks(app: app, w1: w1, w2: w2, names: names)
        let tabs = { (w: TerminalWindow) in w.store.all.reduce(0) { $0 + $1.groups.flatMap(\.tabs).count } }

        // Close Window with window 2's palette in front closes the palette, and only that.
        command("/", in: w2.window)
        let paletteUp = await wait(3) { w2.palette.isOpen }
        if let item = Self.menuItem("window.close") { app.runAction(item) }
        let closedPalette = paletteUp && !w2.palette.isOpen && w2.window.attachedSheet == nil && app.windows.count == 2
        // Close Window on window 2, which runs a job: a sheet. Cancel keeps it; Close ends it.
        app.closeWindow(nil)
        let asked = await wait(3) { second?.window.attachedSheet != nil }
        // While it asks, a key pressed there does nothing, even with `front` on window 1 (as after
        // a click on window 1 and back on the sheet): the menu asks the window the key is for.
        let (t1, t2) = (tabs(w1), tabs(w2))
        app.front = w1
        command("t", in: w2.window)
        try? await Task.sleep(for: .milliseconds(400))
        let heldBySheet = tabs(w1) == t1 && tabs(w2) == t2
        app.front = w2
        Self.buttons(in: second?.window.attachedSheet?.contentView).first { $0.title == "Cancel" }?.performClick(nil)
        let alive = { pids.contains { kill($0, 0) == 0 } }
        let cancelled = await wait(3) { second?.window.attachedSheet == nil } && app.windows.count == 2 && pids.count == 2 && alive()
        // Only while window 2 is still the one in front: Close Window on window 1 would quit.
        if app.windows.count == 2, app.front === second { app.closeWindow(nil) }
        _ = await wait(3) { second?.window.attachedSheet != nil }
        if let sheetWindow = second?.window { confirmSheet(in: sheetWindow) }
        // Under load a closed terminal takes about 4 s to be freed: three short waits, not one.
        let gone = await wait(3) { app.windows.count == 1 }
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        let ended = await wait(3) { !alive() }
        let closed = gone && app.front === w1 && ended
        // A closed window that becomes key again (its palette handing back the keyboard as it
        // closes) is not the one in front.
        w2.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: w2.window))
        let staysClosed = app.front === w1
        let savedOne = app.savedLayout?.windows.count == 1 && app.savedLayout?.otherWindows == nil
        // Window 1 goes on as before: a resize, a tick of the timer and a click in its sidebar
        // reach nothing of the closed window. Then its keyboard, and its close button: the quit.
        await bringToFront(w1, app: app)
        let frame = w1.window.frame
        w1.window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: frame.width - 40, height: frame.height), display: true)
        app.timerTick()
        let shown = w1.store.current, other = w1.store.all.first { $0 !== shown }
        if let other { w1.sidebar.rootView.select(other.id) }
        let clicked = await wait(3) { w1.store.current === other }
        w1.sidebar.rootView.select(shown.id)
        _ = await wait(3) { w1.store.current === shown && w1.window.firstResponder === shown.focusedTab?.surface }
        w1.window.setFrame(frame, display: true)
        let typed = await runInShell("echo WINDOW_$((6*7)) > '\(d)/window-1.txt'", expecting: "window-1.txt", in: w1.window)
        var quits: [String] = []
        app.testQuitProbe = { asks in quits.append("windows=\(app.windows.count) workspaces=\(app.savedLayout?.workspaces.map(\.name) ?? [])" + (asks ? " asks" : "")) }
        w1.window.performClose(nil)
        _ = await wait(2) { !quits.isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        let one = "windows=1 workspaces=[\"Workspace 1\", \"project folder\"]"
        let quitOnce = quits.count == 1 && quits[0].hasPrefix(one)
        // "Close" to window 1's question when the other windows closed while it asked: the quit,
        // without asking again and with its workspaces kept (never its terminals closed first).
        w1.closeAnswered()
        let quitAnswered = quits.count == 2 && quits[1] == one && w1.store.all.count == 2
        app.testQuitProbe = nil
        app.skipQuitConfirmation = false
        check(names[5], closedPalette && asked && heldBySheet && cancelled && closed && staysClosed && savedOne && clicked && typed == "WINDOW_42" && quitOnce && quitAnswered,
              "Close Window closed the palette only=\(closedPalette) asked=\(asked) a key behind the sheet did nothing=\(heldBySheet) cancel kept it=\(cancelled) closed=\(closed) closed one stays out of front=\(staysClosed) saved as one window=\(savedOne) sidebar click=\(clicked) typed=\(typed ?? "-") quit asked \(quits)")
    }

    /// Before a step whose own save is checked: only what the step itself does may save next. A
    /// save still to come (a shell's prompt asks for one) would write the state the step checks for
    /// even with its trigger gone.
    func settled(_ app: AppDelegate) async {
        _ = await wait(2.5) { !app.savePending }
        try? await Task.sleep(for: .milliseconds(300))
        _ = await wait(2.5) { !app.savePending }
    }

    /// The runner's second launch, started with the file `saveArrangement` wrote: everything in
    /// it must be back, with fresh shells in the saved folders.
    func runRestored(app: AppDelegate) async {
        let d = dir.path
        let folder = dir.deletingLastPathComponent().appendingPathComponent("project folder").path
        let real = { (path: String) in realpath(path, nil).map { p in defer { free(p) }; return String(cString: p) } }
        // Both windows, before anything changes which is in front: window 2 was in front, with its
        // two panes, `w2a` (in "project folder") selected and focused before `w2codex`, where it was.
        let second = app.windows.count > 1 ? app.windows[1] : nil, w2ws = second?.workspace, w2a = w2ws?.groups.first?.tabs.first
        let fixture = boundedFile(at: dir.deletingLastPathComponent().appendingPathComponent("layout-fixture.json").path, limit: largestOwnFile)
            .flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) }
        let savedRect = fixture?.otherWindows?.first?.frame.map { $0.split(separator: " ").prefix(4).compactMap { Double($0) } }
        let placed = second.map { w in savedRect.map { r in r.count == 4 && zip([w.window.frame.minX, w.window.frame.minY, w.window.frame.width, w.window.frame.height], r).allSatisfy { abs($0 - $1) <= 1 } } ?? false } ?? false
        check("both windows are back, each with its own workspaces, and the one in front is in front",
              app.windows.count == 2 && app.windows[0].store.all.map(\.name) == ["Workspace 1", "project folder"] && second?.store.all.map(\.name) == ["second window"]
                && w2ws?.groups.map(\.tabs.count) == [2, 1] && w2ws?.groups[0].selected === w2a && w2ws?.focusedTab === w2a && app.front === second && placed,
              "windows=\(app.windows.count) second \(second?.store.all.map(\.name) ?? []) \(w2ws?.groups.map(\.tabs.count) ?? []) front is window 2=\(app.front === second) frame \(second.map { "\($0.window.frame)" } ?? "-") saved \(fixture?.otherWindows?.first?.frame ?? "-") screens \(NSScreen.screens.map { "\($0.frame) visible \($0.visibleFrame)" })")
        // The runner left a marker in this launch's folder, as a launch that was killed does.
        let notice = app.toasts.toasts.first { $0.title == "Termspace quit unexpectedly" }
        let marker = (try? String(contentsOf: LaunchMarker.url(in: app.supportFolder), encoding: .utf8)) ?? ""
        check("after a launch that did not quit cleanly, a toast says so and names when the arrangement was saved; nothing is modal",
              notice?.body.contains("back as saved ") == true && notice?.lines == 3 && NSApp.modalWindow == nil && marker.hasPrefix("\(getpid()) "),
              "toasts=\(app.toasts.toasts.map(\.title)) body=\(notice?.body ?? "-") modal=\(NSApp.modalWindow != nil) marker=\(marker.prefix(30))")
        if let notice { app.toasts.dismiss(id: notice.id) }
        // Each window's default layout came back with it (the fixture's: one pane in window 1, Grid
        // of four in window 2). A change asks for a save in the same turn and is on disk a second
        // later. Window 1's is put back and saved before anything later compares the file's bytes.
        let w1 = app.windows[0], stacked = PaneLayout.presets[2].layout, grid = PaneLayout.presets[4].layout
        let came = (w1.store.newWorkspaceLayout, second?.store.newWorkspaceLayout)
        await settled(app) // a shell's prompt asks for a save too, which would write the change by itself
        let quiet = !app.savePending
        w1.store.newWorkspaceLayout = stacked
        let asked = app.savePending
        let onDisk = { app.layoutFile.flatMap { boundedFile(at: $0.path, limit: largestOwnFile) }.flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) } }
        let written = await wait(2.5) { onDisk().map { $0.newWorkspaceLayout == stacked && $0.otherWindows?.first?.newWorkspaceLayout == grid } == true }
        let found = onDisk().map { "\($0.newWorkspaceLayout.map { "\($0)" } ?? "none") / \($0.otherWindows?.first?.newWorkspaceLayout.map { "\($0)" } ?? "none")" } ?? "no file"
        w1.store.newWorkspaceLayout = .pane
        _ = app.saveLayout()
        check("each window's default layout for new workspaces comes back with it, and a change to it asks for a save at once and is on disk a second later",
              came.0 == .pane && came.1 == grid && quiet && asked && written,
              "came back \(came.0.map { "\($0)" } ?? "none") / \(came.1.map { "\($0)" } ?? "none"); no save waiting before=\(quiet) asked at once=\(asked) on disk=\(written) (\(found))")
        // The rest is about window 1.
        await bringToFront(app.windows[0], app: app)
        let window = app.windows[0].window!, store = app.windows[0].store!
        let names = store.all.map(\.name), ws = store.current
        check("both workspaces are back with their names, and the same one is on screen",
              names == ["Workspace 1", "project folder"] && ws === store.all.last, "\(names) onScreen=\(ws.name)")
        let colours = store.all.map(\.color), secondColours = second?.store.all.map(\.color) ?? [], row = app.windows[0].sidebar.rootView.items.last?.color
        // Window 1's two workspaces hold one group object, window 2's none.
        let groups = store.all.map(\.sidebarGroup), fixtureGroup = groups.first ?? nil
        let shownColours = app.windows[0].sidebar.rootView.items.map { SidebarView.shownColor(of: $0) }
        let oneGroup = groups.count == 2 && groups.allSatisfy { $0 != nil && $0 === fixtureGroup } && fixtureGroup?.name == "fixture group" && fixtureGroup?.color == .blue
            && second?.store.all.allSatisfy { $0.sidebarGroup == nil } == true && shownColours == [.blue, .red]
        check("each workspace's colour and group came back in the saved order", colours == [nil, .red] && secondColours == [.green] && row == .red && oneGroup,
              "window 1 \(colours.map { $0?.title ?? "none" }) window 2 \(secondColours.map { $0?.title ?? "none" }) row \(row?.title ?? "none")"
                + " groups \(groups.map { $0.map { "\($0.name) \($0.color?.title ?? "none")" } ?? "none" }) one object=\(groups.allSatisfy { $0 === fixtureGroup }) shown \(shownColours.map { $0?.title ?? "none" })")
        // The group came back folded: its header, and under it only the workspace on screen.
        let foldedRows = app.windows[0].sidebar.rootView.rows
        let cameBackFolded = fixtureGroup?.collapsed == true && foldedRows == [.header(0), .workspace(1, indented: true)]
        let shape = ws.groups.map(\.tabs.count)
        guard store.all.count == 2, shape == [2, 3], let container = ws.rootView.subviews.first as? SplitContainer else {
            check("the panes and tabs are back in the same arrangement", false, "tabs per group \(shape)"); return
        }
        check("the panes and tabs are back in the same arrangement", container.split.vertical, "tabs per group \(shape)")
        window.layoutIfNeeded()
        let want = ((container.bounds.width - container.dividerThickness) * 0.3).rounded()
        check("the divider is where it was", abs(container.split.ratio - 0.3) < 0.005 && abs(container.dividerPosition - want) <= 1,
              "ratio=\(String(format: "%.3f", container.split.ratio)) at \(Int(container.dividerPosition)) pt, want \(Int(want)) pt")
        let t = ws.groups[0].tabs[0], w = ws.groups[0].tabs[1], u = ws.groups[1].tabs[0], v = ws.groups[1].tabs[1]
        check("tab names, the selected tabs and the keyboard are back",
              v.displayTitle == "agent" && t.displayTitle == "notes" && u.customTitle == nil && ws.groups[0].selected === w && ws.groups[1].selected === u
                && ws.focusedTab === u && window.firstResponder === u.surface,
              "named=\(v.displayTitle) keyboardInSavedTab=\(window.firstResponder === u.surface) focusedTab=\(ws.focusedTab === u)"
                + " keyboard=\(window.firstResponder.map { "\(Swift.type(of: $0))" } ?? "nil") tab=\([t, w, u, v].firstIndex { $0.surface === window.firstResponder } ?? -1)")

        // Where each fresh shell starts. Typing goes to the tab that has the keyboard.
        func cwd(of tab: Tab, _ name: String) async -> String? {
            if ws.focusedTab !== tab { ws.selectTab(tab) }
            _ = await wait(3) { window.firstResponder === tab.surface }
            _ = await prompt(tab)
            _ = await shellPID(name, in: window)
            return await runInShell("pwd -P > '\(d)/cwd-\(name).txt'", expecting: "cwd-\(name).txt", in: window)
        }
        let cwdU = await cwd(of: u, "u"), cwdT = await cwd(of: t, "t"), cwdW = await cwd(of: w, "w")
        check("each terminal starts in the folder its shell was last in",
              cwdU != nil && cwdU == real(folder) && cwdT != nil && cwdT == real(folder + "/sub dir"), "u=\(cwdU ?? "-") t=\(cwdT ?? "-")")
        check("a terminal whose folder is gone starts in the home folder", cwdW != nil && cwdW == real(NSHomeDirectory()), cwdW ?? "-")

        // The remote tab is back as a shell with its ssh line typed. Connecting is the user's Return.
        let remote = ws.groups[1].tabs[2], sshArgs = dir.appendingPathComponent("ssh-args.txt")
        ws.selectTab(remote)
        _ = await wait(3) { window.firstResponder === remote.surface }
        let typedLine = await wait(6) { remote.surface.visibleText().replacingOccurrences(of: "\n", with: "").contains("fake-ssh -- 'tester@host.invalid'") }
        try? await Task.sleep(for: .milliseconds(800))
        check("a restored remote tab has its ssh command typed and has not run it",
              remote.ssh == "tester@host.invalid" && typedLine && !FileManager.default.fileExists(atPath: sshArgs.path),
              "typed=\(typedLine) ran=\(FileManager.default.fileExists(atPath: sshArgs.path))")
        type("\r", in: window)
        let ran = await wait(4) { FileManager.default.fileExists(atPath: sshArgs.path) }
        check("Return connects it", ran)
        _ = await shellPID("restored-remote", in: window)

        // The tab that ran Claude Code (`v`, "agent"): its resume line is typed at its prompt, in
        // the session's own folder and config folder, and nothing ran it (the stand-in records a
        // run). `visibleText` is compared without blanks: the line wraps.
        let firstDir = dir.deletingLastPathComponent(), q = AIResume.shellQuoted
        let exists = { (name: String) in FileManager.default.fileExists(atPath: self.dir.appendingPathComponent(name).path) }
        let squeezed = { (text: String) in text.filter { !$0.isWhitespace } }
        let standIns = AIResume.claude.hasPrefix(dir.path + "/") && AIResume.codex.hasPrefix(dir.path + "/")
        let claudeLine = "cd \(q(folder + "/it's ai")) && CLAUDE_CONFIG_DIR=\(q(firstDir.appendingPathComponent("claude config").path)) "
            + "\(q(AIResume.claude)) --resume \(ClaudeSessions.fixtureSession)"
        ws.selectTab(v)
        _ = await wait(3) { window.firstResponder === v.surface }
        let claudeTyped = await wait(6) { squeezed(v.surface.visibleText()).contains(squeezed(claudeLine)) }
        try? await Task.sleep(for: .milliseconds(800))
        await app.scanAISessions() // a look while it is on offer keeps it
        check("a restored tab that had a Claude Code session has its resume command typed, in its own folder and config folder, and has not run it",
              standIns && claudeTyped && !exists("claude-args.txt") && v.aiOffered && v.pendingInput == nil
                && savedAIs(store.saved).contains { $0.tool == .claude && $0.id == ClaudeSessions.fixtureSession },
              "standIns=\(standIns) typed=\(claudeTyped) ran=\(exists("claude-args.txt")) offered=\(v.aiOffered) saved=\(savedAIs(store.saved).count) screen=\(squeezed(v.surface.visibleText()).suffix(300))")
        // Only a line that names the stand-in is run.
        var resumed: String?
        if standIns, claudeTyped {
            type("\r", in: window)
            _ = await wait(2.5) { exists("claude-args.txt") }
            try? await Task.sleep(for: .milliseconds(150))
            resumed = (try? String(contentsOf: dir.appendingPathComponent("claude-args.txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let over = await wait(2.5) { v.ai == nil }
        let resumedWant = "\(real(folder + "/it's ai") ?? "-")|\(firstDir.appendingPathComponent("claude config").path)||--resume \(ClaudeSessions.fixtureSession)"
        // Only once the line has run: typed after a line left there, this would run it.
        if resumed != nil { _ = await shellPID("restored-agent", in: window) }
        // The resumed session as Claude Code keeps it (the first launch's stand-in and config
        // folder): a look finds it and asks for a save, which reaches the file on disk. Nothing
        // else may be about to save. It keeps running for the power-off and quit looks.
        let claudeConfig = firstDir.appendingPathComponent("claude config")
        var looked = false, lookSaved = false
        if resumed != nil {
            app.claudeFolders = [claudeConfig]
            v.surface.type("sh \(q(firstDir.appendingPathComponent("fake-claude-session").path)) \(q(claudeConfig.path)) \(q(folder + "/it's ai"))", run: true)
            _ = await wait(2.5) { !app.savePending }
            let end = Date().addingTimeInterval(2.5)
            repeat {
                await app.scanAISessions()
                if v.ai != nil { break }
                try? await Task.sleep(for: .milliseconds(200))
            } while Date() < end
            looked = v.ai?.config == claudeConfig.path
            lookSaved = await wait(2.5) { self.claudeSessionOnDisk(app) }
        }
        check("Return resumes it there, and a look finds the resumed session and saves it", resumed == resumedWant && over && looked && lookSaved,
              "ran=\(resumed ?? "-") want \(resumedWant) cleared after=\(over) found again=\(looked) on disk=\(lookSaved)")
        ws.selectTab(remote)
        _ = await wait(3) { window.firstResponder === remote.surface }
        await runRestartSafe(app: app, ws: ws, container: container, u: u, agent: looked ? v : nil)
        // That session ends, and is not kept.
        if looked { v.surface.type("", run: true) }
        _ = await wait(2.5) { v.ai == nil }
        app.claudeFolders = []

        let other = store.all[0], otherTab = other.focusedTab
        check("the workspace that is not on screen came back hidden and is not rendering",
              other.rootView.isHidden && otherTab?.surface.visible == false && v.surface.visible == false)
        command("1", in: window)
        let switched = await wait(3) { store.current === other && window.firstResponder === otherTab?.surface }
        if let otherTab { _ = await prompt(otherTab) }
        _ = await shellPID("first-workspace", in: window)
        let typed = await runInShell("echo RESTORED_$((6*7)) > '\(d)/typed.txt'", expecting: "typed.txt", in: window)
        check("Cmd+1 shows the other restored workspace and its shell takes input", switched && typed == "RESTORED_42", typed ?? "no file")
        // Still folded, with the other one under the header now. The file this launch writes still
        // has the group, folded: read after ⌘1's save (`current` 0), without `LayoutFile.load`.
        let switchedRows = app.windows[0].sidebar.rootView.rows
        let readBack = { app.layoutFile.flatMap { boundedFile(at: $0.path, limit: largestOwnFile) }.flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) } }
        let savedAfter = await wait(3) { readBack()?.current == 0 } ? readBack() : nil
        let keptOnDisk = savedAfter?.current == 0 && savedAfter?.workspaces.last?.sidebarGroup == SavedSidebarGroup(id: 0, name: "fixture group", color: .blue, collapsed: true)
            && savedAfter?.workspaces.last?.color == .red
        check("the folded group came back folded and shows its header and the workspace on screen; ⌘1 puts the other one there, and the file still has the group after a save",
              cameBackFolded && switchedRows == [.header(0), .workspace(0, indented: true)] && keptOnDisk,
              "came back folded=\(cameBackFolded) rows \(foldedRows) after ⌘1 \(switchedRows) on disk current=\(savedAfter?.current ?? -1) group \(savedAfter?.workspaces.last?.sidebarGroup.map { "\($0)" } ?? "none") colour \(savedAfter?.workspaces.last?.color?.title ?? "none")")
        // Window 2's Codex tab (`w2codex`): its line names its CODEX_HOME, and nothing ran it.
        // Nothing is typed into it (its prompt holds the line); the keyboard goes back after.
        let codexTab = w2ws?.groups.first?.tabs.dropFirst().first
        let codexLine = "cd \(q(folder)) && CODEX_HOME=\(q(firstDir.appendingPathComponent("codex home").path)) "
            + "\(q(AIResume.codex)) resume \(CodexSessions.fixtureSession)"
        if let second { await bringToFront(second, app: app) }
        if let codexTab { w2ws?.selectTab(codexTab) }
        // With the Codex half switched off (`AIResume.resumesCodex`), nothing is typed or offered.
        let codexTyped = await wait(AIResume.resumesCodex ? 6 : 1) { codexTab.map { squeezed($0.surface.visibleText()).contains(squeezed(codexLine)) } == true }
        try? await Task.sleep(for: .milliseconds(300))
        check("a restored Codex tab has its resume command typed with its CODEX_HOME, and has not run it",
              codexTab != nil && codexTyped == AIResume.resumesCodex && !exists("codex-args.txt") && codexTab?.aiOffered == AIResume.resumesCodex && codexTab?.pendingInput == nil,
              "typed=\(codexTyped) ran=\(exists("codex-args.txt")) offered=\(codexTab?.aiOffered == true) screen=\(codexTab.map { squeezed($0.surface.visibleText()).suffix(300) } ?? "no tab")")
        if let w2a { w2ws?.selectTab(w2a) }
        _ = await wait(3) { second?.window.firstResponder === w2a?.surface }
        await bringToFront(app.windows[0], app: app)
        if let otherTab { other.selectTab(otherTab) }
        _ = await wait(3) { window.firstResponder === otherTab?.surface }
        // The settings file the app saved in the first launch: font size 18 and a block cursor.
        check("saved settings are read at launch",
              app.settings.cursorStyle == .block && app.settings.fontSize == 18 && app.settings.appearance == .dark && app.settings.appTheme == .frost,
              "cursor=\(app.settings.cursorStyle) size=\(app.settings.fontSize) theme=\(app.settings.appTheme)")
        // That file also moved New Tab from ⌘T to ⌘Y.
        let tabs = { other.groups.flatMap(\.tabs).count }, tabsBefore = tabs()
        command("t", in: window)
        try? await Task.sleep(for: .milliseconds(500))
        let oldKeyDead = tabs() == tabsBefore
        command("y", in: window)
        let newKeyWorks = await wait(3) { tabs() == tabsBefore + 1 }
        if newKeyWorks, let tab = other.focusedTab { _ = await prompt(tab); _ = await shellPID("restored-shortcut", in: window) }
        check("a shortcut changed before the relaunch is still changed: ⌘Y opens a tab and ⌘T does nothing",
              oldKeyDead && newKeyWorks && app.settings.shortcuts == ["tab.new": "cmd+y"] && Self.menuItem("tab.new").flatMap { Shortcut(item: $0) }?.display == "⌘Y",
              "⌘T dead=\(oldKeyDead) ⌘Y works=\(newKeyWorks) saved=\(app.settings.shortcuts)")

        // Window 2's own shell: in its saved folder, and it takes what is typed there (into
        // `w2a`, never `w2codex`, whose prompt holds the resume line).
        // Which window is in front reaches the file by itself, as any change does (nothing else is
        // about to save when it changes).
        var cwdThere: String?, frontSaved = false
        let frontOnDisk = { app.layoutFile.flatMap { boundedFile(at: $0.path, limit: largestOwnFile) }.flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) }?.frontWindow }
        if let second, let w2a {
            _ = await wait(2.5) { !app.savePending }
            await bringToFront(second, app: app)
            let savedSecond = await wait(3) { frontOnDisk() == 1 }
            w2ws?.selectTab(w2a)
            _ = await wait(3) { second.window.firstResponder === w2a.surface }
            _ = await prompt(w2a)
            _ = await shellPID("restored-window-2", of: w2a)
            cwdThere = await runInShell("pwd -P > '\(d)/cwd-window-2.txt'", expecting: "cwd-window-2.txt", of: w2a)
            await bringToFront(app.windows[0], app: app)
            let savedFirst = await wait(3) { frontOnDisk() == 0 }
            frontSaved = savedSecond && savedFirst
        }
        check("window 2's shell starts in its saved folder and takes input, and the window in front is saved as it changes",
              cwdThere != nil && cwdThere == real(folder) && frontSaved, "cwd=\(cwdThere ?? "-") want \(real(folder) ?? "-") front saved=\(frontSaved) on disk now \(frontOnDisk().map(String.init) ?? "-")")
    }

    /// Saving that survives a crash or a restart, in the restored launch (its layout file is
    /// real): a power-off notice, a divider drag and a focus move are saved, a failed save is
    /// reported once and retried, and macOS's quit for a restart does not ask. Starts with the
    /// keyboard in the right pane (`remote`); ends with it in `u`, idle, and every name as it was.
    /// `agent`: a tab running a Claude Code stand-in, or nil; the power-off notice and the quit
    /// must each look at it before they save.
    func runRestartSafe(app: AppDelegate, ws: WorkspaceController, container: SplitContainer, u: Tab, agent: Tab?) async {
        let window = app.window!, d = dir.path
        let file = app.layoutFile ?? dir.appendingPathComponent("no layout file")
        // Read without `LayoutFile.load`, which would move a file it can't read aside.
        func onDisk() -> SavedWorkspace? {
            boundedFile(at: file.path, limit: largestOwnFile).flatMap { try? JSONDecoder().decode(SavedLayout.self, from: $0) }?.workspaces.last
        }
        func ratioOnDisk() -> Double? { if case .split(_, let ratio, _, _) = onDisk()?.root { ratio } else { nil } }
        func namesOnDisk() -> [String?] {
            func titles(_ node: SavedNode) -> [String?] {
                switch node {
                case .group(let tabs, _): tabs.map(\.title)
                case .split(_, _, let first, let second): titles(first) + titles(second)
                }
            }
            return onDisk().map { titles($0.root) } ?? []
        }
        let tabCount = { app.store.all.reduce(0) { $0 + $1.groups.flatMap(\.tabs).count } }

        container.split.ratio = 0.42 // no save is asked for by this
        container.needsLayout = true
        window.layoutIfNeeded()
        let tabsBefore = tabCount()
        // As if no look had found the session yet: the notice's own look must, before its save.
        agent?.ai = nil
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: NSWorkspace.shared)
        let savedAtOnce = ratioOnDisk(), aiAtOnce = agent == nil || claudeSessionOnDisk(app)
        let alive = await runInShell("echo POWER_$((6*7)) > '\(d)/poweroff.txt'", expecting: "poweroff.txt", in: window)
        check("a power-off notice saves at once, with the AI sessions running, and asks or ends nothing",
              savedAtOnce.map { abs($0 - 0.42) < 0.0005 } == true && aiAtOnce && NSApp.modalWindow == nil && window.attachedSheet == nil && tabCount() == tabsBefore && alive == "POWER_42",
              "ratio on disk right after=\(savedAtOnce.map { String(format: "%.3f", $0) } ?? "nil") AI session on disk=\(aiAtOnce) modal=\(NSApp.modalWindow != nil) tabs \(tabsBefore)→\(tabCount()) shell=\(alive ?? "-")")

        await settled(app)
        window.layoutIfNeeded()
        drag(from: container.convert(NSPoint(x: container.dividerPosition + container.dividerThickness / 2, y: container.bounds.midY), to: nil), by: [30, 60], in: window)
        let dragged = await wait(2.5) { abs(container.split.ratio - 0.42) > 0.01 && ratioOnDisk().map { abs($0 - container.split.ratio) < 0.005 } == true }
        let ratioAfter = ratioOnDisk()
        await settled(app)
        arrow(0x7B, NSLeftArrowFunctionKey, [.command, .option], in: window)
        let left = await wait(2.5) { onDisk()?.focusedGroup == 0 }
        await settled(app)
        arrow(0x7C, NSRightArrowFunctionKey, [.command, .option], in: window)
        let right = await wait(2.5) { onDisk()?.focusedGroup == 1 }
        check("a divider drag and a move of the keyboard to another pane are saved within 2 s", dragged && left && right && ws.focusedGroup === ws.groups[1],
              "ratio in app \(String(format: "%.3f", container.split.ratio)) on disk \(ratioAfter.map { String(format: "%.3f", $0) } ?? "nil"); focus on disk after ⌥⌘← \(left), after ⌥⌘→ \(right)")

        // The layout file's folder is made read-only for this (it holds the first launch's files
        // too), as briefly as possible and always given back.
        await settled(app)
        let folder = file.deletingLastPathComponent(), before = try? Data(contentsOf: file)
        // Given back as it was (the runner's folder is 0700), not widened.
        let mode = mode_t((try? FileManager.default.attributesOfItem(atPath: folder.path))?[.posixPermissions] as? Int ?? 0o700)
        let lifetime = app.toasts.lifetime
        app.toasts.lifetime = .seconds(60) // a slow run must not let the report time out between looks
        let title = "Couldn't save workspaces"
        var failed = false, once = false, kept = false, retried = false, waitedFailed = false, reports: [String] = [], first: Toast?
        do {
            chmod(folder.path, 0o555)
            defer { chmod(folder.path, mode) }
            ws.rename(u, to: "unsaved 1")
            failed = await wait(2.5) { app.toasts.toasts.contains { $0.title == title } }
            first = app.toasts.toasts.first { $0.title == title }
            ws.rename(u, to: "unsaved 2")
            _ = await wait(2.5) { !app.savePending } // the second failed write is behind us
            reports = app.toasts.toasts.filter { $0.title == title }.map(\.body)
            once = first != nil && app.toasts.toasts.filter { $0.title == title }.map(\.id) == [first!.id]
            kept = before != nil && (try? Data(contentsOf: file)) == before
            waitedFailed = !app.saveLayout() // as at quit, where no answer comes back after it
        }
        // The same name again: what failed to be written must not count as written.
        ws.rename(u, to: "unsaved 2")
        retried = await wait(2.5) { namesOnDisk().contains("unsaved 2") }
        // And once more: the same bytes are not written again (each write is a new file, a new number).
        let fileNumber = { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.systemFileNumber] as? Int }
        let written = fileNumber()
        ws.rename(u, to: "unsaved 2")
        _ = await wait(2.5) { !app.savePending }
        let unchangedNotWritten = written != nil && fileNumber() == written
        // A second run of failures, the first report still up: reported again, in its place.
        var again = false, replaced = false
        do {
            chmod(folder.path, 0o555)
            defer { chmod(folder.path, mode) }
            ws.rename(u, to: "unsaved 3")
            again = await wait(2.5) { app.toasts.toasts.contains { $0.title == title && $0.id != first?.id } }
            replaced = app.toasts.toasts.filter { $0.title == title }.count == 1
        }
        ws.rename(u, to: "")
        app.toasts.lifetime = lifetime
        app.toasts.toasts.filter { $0.title == title }.forEach { app.toasts.dismiss(id: $0.id) }
        check("a save that fails keeps the old file, says so once per run of failures (a save that waits, at once), and the next change after the fix is saved",
              failed && once && kept && waitedFailed && retried && unchangedNotWritten && again && replaced,
              "reported=\(failed) once=\(once) old file kept=\(kept) waiting save says it failed=\(waitedFailed) saved after the fix=\(retried) same bytes not rewritten=\(unchangedNotWritten) "
              + "reported again after a save worked=\(again) in the first one's place=\(replaced) report=\(reports.first ?? "-")")

        ws.selectTab(u)
        _ = await wait(3) { window.firstResponder === u.surface }
        type("sleep 20\r", in: window)
        let busy = await wait(3) { u.surface.needsConfirmClose }
        var asked: [Bool] = [], modal = false, form = "a real quit event sent to this app"
        // Each quit looks at the AI sessions first: `agent`'s is forgotten before each event.
        var looked: [Bool] = []
        app.testQuitProbe = { asked.append($0); looked.append(agent?.ai != nil) } // the quit is cancelled: the app stays
        do {
            agent?.ai = nil
            _ = try QuitEvent.make(reason: kAERestart, target: .currentProcess()).sendEvent(options: [.noReply], timeout: 2)
            _ = await wait(2.5) { asked.count == 1 }
            modal = NSApp.modalWindow != nil
            agent?.ai = nil
            _ = try QuitEvent.make(reason: nil, target: .currentProcess()).sendEvent(options: [.noReply], timeout: 2)
            _ = await wait(2.5) { asked.count == 2 }
        } catch {
            // Only when this app may not send itself an event: the rule alone, as the pure check has it.
            form = "the rule alone (\(error))"
            asked = [!QuitEvent.isSessionEnd(QuitEvent.make(reason: kAERestart)), !QuitEvent.isSessionEnd(QuitEvent.make(reason: nil))]
        }
        // An event still unanswered must not reach the real quit later (a modal question, or a
        // quit mid-run): it keeps being cancelled until `exitLastTab`.
        app.testQuitProbe = asked.count == 2 ? nil : { _ in }
        note("quitEvent", form)
        control("c", in: window)
        let idle = await wait(3) { !u.surface.needsConfirmClose }
        // Only real events reach the look; the rule alone (the fallback above) has none to check.
        let quitLooked = agent == nil || form.hasPrefix("the rule alone") || looked == [true, true]
        check("macOS's quit for a restart quits without asking; a plain quit still asks; both look at the AI sessions first",
              busy && asked == [false, true] && !modal && idle && quitLooked,
              "asked=\(asked) (restart, plain) busy=\(busy) modal=\(modal) idle after=\(idle) AI session found at each quit=\(looked) via \(form)")
    }

    /// The shortcut table and the commands that came with it: focus by direction and in order,
    /// Close Pane, a question in front, the Connect question, workspaces in order, text size,
    /// Clear and Rename Tab. Starts and ends with one workspace, one tab (`a`) and the keyboard in it.
    func runShortcuts(app: AppDelegate, a: Tab) async {
        let window = app.window!, ws = app.workspace!, store = app.store!, d = dir.path
        let tabs = { ws.groups.flatMap(\.tabs).count }
        let keyboardIn = { (tab: Tab?) in tab != nil && ws.focusedTab === tab && window.firstResponder === tab?.surface }

        let rules = Shortcuts.selfCheck()
        check("shortcuts: the table, the text form and the rules for changing them hold their own checks", rules.isEmpty, rules.joined(separator: "; "))

        let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        let missing = Shortcuts.actions.filter { action in
            Self.menuItem(action.id).map { Shortcut(item: $0) != action.shortcut || $0.action != #selector(AppDelegate.runAction(_:)) || $0.target !== app } ?? true
        }
        // Keys with ⌘ or ⌃ only: macOS adds items of its own to the Edit and Window menus, some on the Globe key alone.
        let keys = items.compactMap { Shortcut(item: $0) }.filter(\.hasCommandOrControl)
        check("every command in the table has a menu item that carries its shortcut, and no two menu items share a key",
              missing.isEmpty && Set(keys).count == keys.count && keys.count > Shortcuts.actions.compactMap(\.shortcut).count,
              "missing=\(missing.map(\.id)) keys=\(keys.count) distinct=\(Set(keys).count)")

        // The macOS conventions: title → key as shown, and the action it sends.
        let fixed = ["Settings…": ("⌘,", "showSettings:"), "Hide Termspace": ("⌘H", "hide:"), "Hide Others": ("⌥⌘H", "hideOtherApplications:"),
                     "Quit Termspace": ("⌘Q", "terminate:"), "Undo": ("⌘Z", "undo:"), "Redo": ("⇧⌘Z", "redo:"), "Cut": ("⌘X", "cut:"), "Copy": ("⌘C", "copy:"),
                     "Paste": ("⌘V", "paste:"), "Select All": ("⌘A", "selectAll:"), "Minimize": ("⌘M", "performMiniaturize:"),
                     "Enter Full Screen": ("⌃⌘F", "toggleFullScreen:")]
        // "Some item with this title": macOS 27 puts Globe+F on Enter Full Screen and keeps ⌃⌘F on
        // a hidden second item that it adds.
        // A title only has to start with its word: in an active app AppKit names Undo and Redo after
        // what they would undo ("Undo Typing"). A miss shows the titles that carry the wanted action.
        let wrong = fixed.filter { title, want in
            !items.contains { $0.title.hasPrefix(title) && Shortcut(item: $0)?.display == want.0 && $0.action.map(NSStringFromSelector) == want.1 }
        }.map { title, want in
            "\(title) (\(items.filter { $0.action.map(NSStringFromSelector) == want.1 }.map { "\($0.title) \(Shortcut(item: $0)?.display ?? "-")" }.joined(separator: ", ")))"
        }.sorted()
        let unkeyed = ["Show All": "unhideAllApplications:", "Zoom": "performZoom:"].allSatisfy { title, action in
            items.contains { $0.title == title && $0.keyEquivalent.isEmpty && $0.action.map(NSStringFromSelector) == action }
        }
        check("the app, Edit and Window menus carry the fixed macOS keys (⌘, ⌘H ⌥⌘H ⌘Q ⌘Z ⇧⌘Z ⌘X ⌘C ⌘V ⌘A ⌘M ⌃⌘F)", wrong.isEmpty && unkeyed, "wrong=\(wrong) unkeyed=\(unkeyed)")

        // Three panes: `a` on the left; on the right `b` above `c`.
        command("d", in: window)
        let splitRight = await wait(3) { ws.groups.count == 2 && ws.focusedTab !== a }
        let b = ws.focusedTab
        if splitRight, let b { _ = await prompt(b); _ = await shellPID("keys-b", in: window) }
        post(2, chars: "D", flags: [.command, .shift], in: window)
        let splitDown = await wait(3) { ws.groups.count == 3 && ws.focusedTab !== b }
        let c = ws.focusedTab
        if splitDown, let c { _ = await prompt(c); _ = await shellPID("keys-c", in: window) }
        guard splitRight, splitDown, let b, let c, b !== a, c !== b else {
            check("⌥⌘↑, ⌥⌘↓ and ⌥⌘→ move the keyboard to the pane above, below and to the right", false, "panes=\(ws.groups.count)"); return
        }
        window.layoutIfNeeded()
        arrow(0x7E, NSUpArrowFunctionKey, [.command, .option], in: window)
        let up = await wait(3) { keyboardIn(b) }
        arrow(0x7D, NSDownArrowFunctionKey, [.command, .option], in: window)
        let down = await wait(3) { keyboardIn(c) }
        arrow(0x7B, NSLeftArrowFunctionKey, [.command, .option], in: window)
        let left = await wait(3) { keyboardIn(a) }
        arrow(0x7C, NSRightArrowFunctionKey, [.command, .option], in: window)
        let right = await wait(3) { keyboardIn(b) || keyboardIn(c) }
        check("⌥⌘↑, ⌥⌘↓ and ⌥⌘→ move the keyboard to the pane above, below and to the right", up && down && left && right,
              "up=\(up) down=\(down) left=\(left) right=\(right)")

        ws.focus(a)
        var hops: [Bool] = []
        for (key, code, want) in [("]", UInt16(30), b), ("]", 30, c), ("]", 30, a), ("[", 33, c), ("[", 33, b)] {
            post(code, chars: key, flags: [.command], in: window)
            hops.append(await wait(3) { keyboardIn(want) })
        }
        check("⌘] and ⌘[ go to the next and the previous pane and wrap around", hops == [true, true, true, true, true], "\(hops)")

        // Close Pane on a pane with two idle tabs: both go, nobody is asked.
        ws.focus(c)
        command("t", in: window)
        let second = await wait(3) { ws.group(of: c)?.tabs.count == 2 && ws.focusedTab !== c }
        if second, let c2 = ws.focusedTab { _ = await prompt(c2); _ = await shellPID("keys-c2", in: window) }
        post(13, chars: "w", flags: [.command, .option], in: window)
        let closedPane = await wait(4) { ws.groups.count == 2 && ws.group(of: c) == nil }
        let neighbour = ws.focusedTab
        check("⌥⌘W closes the focused pane with both its tabs without asking, and a neighbour gets the keyboard",
              second && closedPane && tabs() == 2 && window.attachedSheet == nil && (neighbour === a || neighbour === b) && window.firstResponder === neighbour?.surface,
              "twoTabs=\(second) closed=\(closedPane) tabsLeft=\(tabs()) sheet=\(window.attachedSheet != nil)")
        if window.attachedSheet != nil { confirmSheet(in: window) } // don't let a wrong sheet swallow the rest of the run
        _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }

        // With something running the pane asks first, once. While the question is up no command
        // changes what is behind it, and a second Close Pane does not ask a second time.
        ws.focus(b)
        let onB = await wait(3) { keyboardIn(b) }
        if onB { type("sleep 300\r", in: window) }
        try? await Task.sleep(for: .milliseconds(700))
        post(13, chars: "w", flags: [.command, .option], in: window)
        let asked = await wait(2) { window.attachedSheet != nil }
        let sheet = window.attachedSheet, shape = [tabs(), ws.groups.count, store.all.count]
        command("t", in: window)
        command("d", in: window)
        command("w", in: window)
        command("n", in: window)
        post(13, chars: "w", flags: [.command, .option], in: window)
        try? await Task.sleep(for: .milliseconds(600))
        check("with a question up, ⌘T, ⌘D, ⌘W, ⌘N and ⌥⌘W change nothing behind it",
              asked && [tabs(), ws.groups.count, store.all.count] == shape && window.attachedSheet === sheet,
              "asked=\(asked) tabs, panes, workspaces \(shape)→\([tabs(), ws.groups.count, store.all.count]) sameQuestion=\(window.attachedSheet === sheet)")
        if asked { confirmSheet(in: window) }
        let closedBusy = await wait(4) { ws.groups.count == 1 && ws.group(of: b) == nil && keyboardIn(a) }
        check("⌥⌘W asks once when something runs in the pane, and Close closes it", onB && asked && closedBusy, "asked=\(asked) closed=\(closedBusy) panes=\(ws.groups.count)")
        // Whatever went wrong above, the rest starts from one tab.
        for tab in ws.groups.flatMap(\.tabs) where tab !== a { ws.close(tab, force: true) }
        // The question above must be gone for good: while one is up, the next key would do nothing.
        let settled = await wait(4) { tabs() == 1 && keyboardIn(a) && window.attachedSheet == nil && TerminalSurfaceView.pendingFrees == 0 }

        // The Connect question, opened by its key and cancelled.
        post(40, chars: "K", flags: [.command, .shift], in: window)
        let connectAsked = await wait(3) { window.attachedSheet != nil }
        let hasHostField = Self.views(NSComboBox.self, in: window.attachedSheet?.contentView).count == 1
        Self.buttons(in: window.attachedSheet?.contentView).first { $0.title == "Cancel" }?.performClick(nil)
        let cancelled = await wait(3) { window.attachedSheet == nil }
        check("⇧⌘K asks for a host; Cancel opens nothing and leaves the keyboard in the terminal",
              settled && connectAsked && hasHostField && cancelled && tabs() == 1 && keyboardIn(a),
              "settled=\(settled) asked=\(connectAsked) field=\(hasHostField) cancelled=\(cancelled)")

        // Three workspaces, so that next and previous are not the same step.
        let ws1 = store.current
        var opened: [WorkspaceController] = []
        for name in ["keys-ws2", "keys-ws3"] {
            let count = store.all.count
            command("n", in: window)
            guard await wait(3, { store.all.count == count + 1 && store.current !== ws1 }), let tab = store.current.focusedTab else { continue }
            opened.append(store.current)
            _ = await prompt(tab)
            _ = await shellPID(name, in: window)
        }
        var seen: [Bool] = []
        if opened.count == 2 {
            for (key, code, want) in [("]", UInt16(30), ws1), ("[", 33, opened[1]), ("[", 33, opened[0])] {
                post(code, chars: key, flags: [.command, .control], in: window)
                seen.append(await wait(3) { store.current === want && window.firstResponder === want.focusedTab?.surface })
            }
        }
        check("⌃⌘] and ⌃⌘[ go to the next and the previous workspace and wrap around", seen == [true, true, true], "opened=\(opened.count) \(seen)")
        for extra in opened { store.close(extra, force: true) }
        // The text-size step types into whatever has the keyboard, so it only counts from `a`.
        let backInA = await wait(4) { store.all.count == 1 && store.current === ws1 && keyboardIn(a) && TerminalSurfaceView.pendingFrees == 0 }

        // Text size. ⌘+ is posted as the "+" character with Shift, which is what a US keyboard sends.
        let cols = { (s: String?) in Int(s?.split(separator: " ").last ?? "") ?? 0 }
        let savedSize = { (try? Data(contentsOf: self.dir.appendingPathComponent("settings.json"))).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }?.fontSize }
        let before = await runInShell("stty size > '\(d)/keys-size-1.txt'", expecting: "keys-size-1.txt", in: window)
        post(24, chars: "+", flags: [.command, .shift], in: window)
        let bigger = await wait(3) { app.settings.fontSize == 14 }
        command("-", in: window)
        let smaller = await wait(3) { app.settings.fontSize == 13 }
        post(24, chars: "+", flags: [.command, .shift], in: window)
        post(24, chars: "+", flags: [.command, .shift], in: window)
        let twice = await wait(3) { app.settings.fontSize == 15 }
        app.applySettings()
        let saved = savedSize()
        try? await Task.sleep(for: .milliseconds(400))
        let after = await runInShell("stty size > '\(d)/keys-size-2.txt'", expecting: "keys-size-2.txt", in: window)
        command("0", in: window)
        let actual = await wait(3) { app.settings.fontSize == 13 }
        app.applySettings()
        check("⌘+, ⌘- and ⌘0 change the text size: in the open terminal, in the settings and in the saved file",
              backInA && bigger && smaller && twice && actual && saved == 15 && savedSize() == 13 && cols(before) > 0 && cols(after) > 0 && cols(after) < cols(before),
              "inA=\(backInA) 14=\(bigger) 13=\(smaller) 15=\(twice) back=\(actual) saved=\(saved ?? 0) columns \(cols(before))→\(cols(after))")
        try? await Task.sleep(for: .milliseconds(400)) // the terminal takes size 13 again before the next step types

        // Clear: what was on the screen is gone, the prompt is still there.
        type("echo CLEAR_ME_$((6*7))\r", in: window)
        let printed = await wait(3) { a.surface.visibleText().contains("CLEAR_ME_42") }
        command("k", in: window)
        let clearedScreen = await wait(3) { !a.surface.visibleText().contains("CLEAR_ME") }
        check("⌘K clears the terminal's screen", printed && clearedScreen && a.surface.visibleText().contains("%"), "printed=\(printed) cleared=\(clearedScreen)")

        // Rename Tab has no key of its own: run from its menu item, as the palette does.
        let renameItem = Self.menuItem("tab.rename")
        if let renameItem, let menu = renameItem.menu { menu.performActionForItem(at: menu.index(of: renameItem)) }
        let editingName = await wait(3) { window.firstResponder is NSTextView }
        // Only into a name field: typed into the shell it would spoil the next command.
        if editingName { type("Dropped", in: window) }
        post(53, chars: "\u{1b}", in: window) // Esc
        let dropped = await wait(3) { keyboardIn(a) }
        check("Rename Tab starts a rename without the mouse; Esc drops the typed name and gives the keyboard back to the terminal",
              renameItem != nil && editingName && dropped && a.customTitle == nil, "editing=\(editingName) back=\(dropped) name=\(a.customTitle ?? "none")")
        type("clear\r", in: window)
    }

    /// Runs a small reader in the focused shell that writes every byte it gets as hex, posts the
    /// keys `press` sends, and returns what arrived ("1b5b5a" for Esc [ Z). The terminal is raw
    /// while it reads, so Ctrl+C is a byte and not an interrupt. `kitty` = with the kitty keyboard
    /// protocol switched on, as agents and editors do.
    /// The reader stops at the letter q, which this types last, or by itself after 6 seconds: a key
    /// that sends the wrong bytes fails its check and never eats what is typed later.
    func bytes(_ name: String, kitty: Bool = false, from surface: TerminalSurfaceView, in window: NSWindow, _ press: () -> Void) async -> String {
        let out = dir.appendingPathComponent("bytes-\(name).txt"), done = dir.appendingPathComponent("bytes-\(name).done")
        for old in [out, done] { try? FileManager.default.removeItem(at: old) }
        // The reader says "RDY7", the next one "RDY14", and so on. The word is put together when
        // the reader runs, so it is on screen only once that reader reads, never from the typed
        // command or from an earlier reader.
        readers += 1
        let reader = "perl -e '$|=1; print STDERR \"RDY\".(\(readers)*7); alarm 6; $SIG{ALRM}=sub{exit}; "
            + "while(sysread(STDIN,$c,1)){last if $c eq \"q\"; printf \"%02x\",ord $c}'"
        type((kitty ? #"printf '\e[>1u'; "# : "") + "stty raw -echo; \(reader) > '\(out.path)'; stty sane; " + (kitty ? #"printf '\e[<u'; "# : "")
             + "echo > '\(done.path)'\r", in: window)
        let word = "RDY\(readers * 7)"
        let ready = await wait(5) { surface.visibleText().replacingOccurrences(of: "\n", with: "").contains(word) }
        // Only into the reader: at a shell prompt Ctrl+D would end the shell and with it the run.
        if ready {
            press()
            type("q", in: window)
        }
        // Also when it never showed up: a late reader ends by itself, and must have before more is typed.
        let finished = await wait(8) { FileManager.default.fileExists(atPath: done.path) }
        let got = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
        type("clear\r", in: window)
        return ready && finished ? got : "reader ready=\(ready) finished=\(finished) got=\(got)"
    }

    /// The keys that belong to the program in the terminal reach it byte for byte, the keys the
    /// generated config binds do what it says, and Option is Meta. Starts and ends with the
    /// default settings and the keyboard in `a`.
    func runTerminalKeys(app: AppDelegate, a: Tab) async {
        let window = app.window!, surface = a.surface
        let fn: NSEvent.ModifierFlags = [.numericPad, .function]
        let key = { (scalar: Int) in String(UnicodeScalar(scalar)!) }
        func expect(_ name: String, _ got: String, _ want: String) { check(name, got == want, "got \(got) want \(want)") }

        var got = await bytes("own", from: surface, in: window) {
            post(53, chars: "\u{1b}", in: window)                      // Esc
            post(48, chars: "\u{19}", flags: [.shift], in: window)     // Shift+Tab
            post(36, chars: "\r", flags: [.shift], in: window)         // Shift+Enter
            post(36, chars: "\r", flags: [.control], in: window)       // Ctrl+Enter
            post(36, chars: "\r", flags: [.option], in: window)        // Option+Enter
        }
        expect("Esc, Shift+Tab, Shift+Enter, Ctrl+Enter and Option+Enter reach the program untouched", got,
               "1b" + "1b5b5a" + "1b5b32373b323b31337e" + "1b5b32373b353b31337e" + "1b0d")

        // In front of ssh, Shift+Enter goes as Ctrl+J (`TerminalSurfaceView.keyCarriers`): here the
        // reader (perl) stands in for ssh. Plain Enter and Option+Enter stay as they are.
        TerminalSurfaceView.keyCarriers.insert("perl")
        got = await bytes("ssh", from: surface, in: window) {
            post(36, chars: "\r", flags: [.shift], in: window)         // Shift+Enter
            post(36, chars: "\r", in: window)                          // Enter
            post(36, chars: "\r", flags: [.option], in: window)        // Option+Enter
        }
        TerminalSurfaceView.keyCarriers.remove("perl")
        expect("In front of ssh, Shift+Enter arrives as Ctrl+J (a new line in Claude Code and Codex); Enter and Option+Enter as they are", got,
               "0a" + "0d" + "1b0d")

        got = await bytes("ctrl", from: surface, in: window) {
            for ch in "cdlrobtgsvj" { control(ch, in: window) }
            for ch in "xexk]" { control(ch, in: window) }                // Ctrl+X Ctrl+E, Ctrl+X Ctrl+K, Ctrl+]
        }
        expect("Ctrl+C D L R O B T G S V J, the Ctrl+X pairs and Ctrl+] reach the program as their control bytes", got,
               "03040c120f02140713160a" + "1805180b" + "1d")

        got = await bytes("meta", from: surface, in: window) {
            // Option+¥ on a Japanese keyboard. The terminal works out what a key types from the
            // keyboard it came from, and a made-up NSEvent counts as a US keyboard, which has no
            // ¥ key. So this one is made from a CGEvent that says "Japanese keyboard" (type 42).
            // Such an event has no window, so it is handed to ours directly, and so it arrives
            // before the keys below, which go through the queue.
            for down in [true, false] {
                guard let yen = CGEvent(keyboardEventSource: nil, virtualKey: 0x5D, keyDown: down) else { continue }
                yen.flags = .maskAlternate
                yen.setIntegerValueField(.keyboardEventKeyboardType, value: 42)
                if let event = NSEvent(cgEvent: yen) { window.sendEvent(event) }
            }
            // Option+letter is posted with the character macOS types for it (π for P), as a real key has.
            for (code, typed, plain) in [(UInt16(35), "π", "p"), (17, "†", "t"), (31, "ø", "o"), (13, "∑", "w")] {
                post(code, chars: typed, unmodified: plain, flags: [.option], in: window)
            }
            post(0x7E, chars: key(NSUpArrowFunctionKey), flags: fn.union(.option), in: window)   // Option+↑
        }
        expect("Option is Meta: Option+¥ on a Japanese keyboard types a backslash, Option+P T O W arrive as Esc and the letter, Option+↑ as its own sequence", got,
               "5c" + "1b70" + "1b74" + "1b6f" + "1b77" + "1b5b313b3341")

        app.settingsWindow.apply { $0.optionAsMeta = .off }
        app.applySettings()
        try? await Task.sleep(for: .milliseconds(400)) // the terminal takes the new config
        got = await bytes("option-off", from: surface, in: window) { post(35, chars: "π", unmodified: "p", flags: [.option], in: window) }
        app.settingsWindow.apply { $0.optionAsMeta = .both }
        app.applySettings()
        try? await Task.sleep(for: .milliseconds(400))
        check("with Option as Meta off, Option+P types its character (π), and the setting goes back", got == "cf80" && app.settings.optionAsMeta == .both && app.configDiagnostics.isEmpty,
              "got \(got) want cf80")

        got = await bytes("editing", from: surface, in: window) {
            post(0x7C, chars: key(NSRightArrowFunctionKey), flags: fn.union(.command), in: window)   // ⌘→
            post(51, chars: "\u{7f}", flags: [.command], in: window)                                 // ⌘⌫
            post(0x7B, chars: key(NSLeftArrowFunctionKey), flags: fn.union(.option), in: window)     // ⌥←
            post(0x7C, chars: key(NSRightArrowFunctionKey), flags: fn.union(.option), in: window)    // ⌥→
        }
        expect("⌘→, ⌘⌫, ⌥← and ⌥→ edit the line (end, delete to start, word back, word forward)", got, "05" + "15" + "1b62" + "1b66")

        got = await bytes("kitty", kitty: true, from: surface, in: window) {
            post(36, chars: "\r", flags: [.shift], in: window)
            post(36, chars: "\r", flags: [.control], in: window)
            post(35, chars: "π", unmodified: "p", flags: [.option], in: window)
        }
        expect("in the kitty keyboard mode Shift+Enter, Ctrl+Enter and Option+P arrive as Esc[13;2u, Esc[13;5u and Esc[112;3u", got,
               "1b5b31333b3275" + "1b5b31333b3575" + "1b5b3131323b3375")

        // Scrollback by keyboard: 200 lines, a page up, and back to the end.
        type("for i in {1..200}; do echo LINE_$i; done\r", in: window)
        let printed = await wait(4) { surface.visibleText().contains("LINE_200") }
        post(116, chars: key(NSPageUpFunctionKey), flags: [.command, .function], in: window)
        let scrolledUp = await wait(3) { !surface.visibleText().contains("LINE_200") && surface.visibleText().contains("LINE_1") }
        post(119, chars: key(NSEndFunctionKey), flags: [.command, .function], in: window)
        let atEnd = await wait(3) { surface.visibleText().contains("LINE_200") }
        check("⌘PageUp scrolls back through the output and ⌘End returns to the last line", printed && scrolledUp && atEnd,
              "printed=\(printed) up=\(scrolledUp) end=\(atEnd)")
        type("clear\r", in: window)
    }

    /// Changing shortcuts in Settings: recording, a key that moves from another command, a fixed
    /// key, a terminal key, Esc, Delete, Reset, and the hints that follow. Starts and ends with
    /// the default shortcuts, Settings closed on its Appearance pane, one tab and the keyboard in `a`.
    func runShortcutSettings(app: AppDelegate, a: Tab) async {
        let window = app.window!, ws = app.workspace!, bar = app.content.titleBar, d = dir.path
        let section = app.settingsWindow.shortcuts, settings = app.settingsWindow.window, paneTabs = app.settingsWindow.tabs
        let tabs = { ws.groups.flatMap(\.tabs).count }
        let keyboardInA = { ws.focusedTab === a && window.firstResponder === a.surface }
        /// The line under a command's row, and the key its menu item has.
        func line(_ id: String) -> String { Shortcuts.action(id).flatMap { section.host.rootView.line(for: $0) } ?? "" }
        func menuKey(_ id: String) -> String { Self.menuItem(id).flatMap { Shortcut(item: $0) }?.display ?? "none" }
        /// Starts recording for `id`, posts one key to the Settings window, and has the app take
        /// the change at once. False when recording did not end with that key.
        func record(_ id: String, _ code: UInt16, _ chars: String, unmodified: String? = nil, _ flags: NSEvent.ModifierFlags) async -> Bool {
            section.beginRecording(id)
            post(code, chars: chars, unmodified: unmodified, flags: flags, in: settings)
            let ended = await wait(3) { section.recording == nil }
            app.applySettings()
            return ended
        }
        /// A tab the test opened: its shell is recorded, then it is closed again. True when that
        /// leaves one tab and the keyboard in `a`, which the next step starts from.
        func closeExtraTab(_ name: String) async -> Bool {
            if let tab = ws.focusedTab, tab !== a {
                _ = await prompt(tab)
                _ = await shellPID(name, in: window)
                ws.close(tab, force: true)
            }
            return await wait(3) { tabs() == 1 && keyboardInA() && TerminalSurfaceView.pendingFrees == 0 }
        }
        func resetAll() {
            section.host.rootView.resetAll()
            app.applySettings()
        }

        // Settings is its own window; the tabs in its title bar are clicked like any control.
        app.showSettings(nil)
        let shown = await wait(3) { settings.isVisible }
        settings.layoutIfNeeded() // the tabs have their place in the title bar before one is clicked
        click(at: NSPoint(x: SettingsTabs.center(of: .shortcuts, width: paneTabs.bounds.width), y: paneTabs.bounds.midY), of: paneTabs, in: settings)
        let switched = await wait(3) { section.showsShortcuts }

        let recorded = await record("tab.new", 16, "y", [.command])
        let before = tabs()
        command("t", in: window)
        try? await Task.sleep(for: .milliseconds(400))
        let oldKeyDead = tabs() == before
        command("y", in: window)
        let newKeyWorks = await wait(3) { tabs() == before + 1 }
        check("a shortcut recorded in Settings works at once (⌘Y opens a tab) and the old key (⌘T) does nothing",
              shown && switched && recorded && app.settings.shortcuts == ["tab.new": "cmd+y"] && menuKey("tab.new") == "⌘Y" && oldKeyDead && newKeyWorks,
              "shown=\(shown) section=\(switched) recorded=\(recorded) saved=\(app.settings.shortcuts) menu=\(menuKey("tab.new")) ⌘T dead=\(oldKeyDead) ⌘Y works=\(newKeyWorks)")
        let oneTabAgain = await closeExtraTab("keys-recorded")

        // Everything that shows a shortcut follows: the search pill, tooltips, the sidebar's value, a palette row.
        let recordedPalette = await record("palette.toggle", 35, "P", [.command, .shift])
        let plus = ws.view(for: ws.groups[0]).flatMap { Self.views(TabStripView.self, in: $0).first }?.subviews.compactMap { $0 as? NSButton }.first
        post(35, chars: "P", flags: [.command, .shift], in: window)
        let openedByNewKey = await wait(3) { app.palette.isOpen }
        let row = app.palette.results.first { $0.title == "New Tab" }?.shortcut
        app.palette.close()
        check("the search pill's hint, the tooltips, the sidebar and the palette's rows show the changed shortcuts",
              oneTabAgain && recordedPalette && bar.searchButton.hint == "⇧⌘P" && bar.searchButton.toolTip?.hasSuffix("(⇧⌘P)") == true && bar.newTabButton.toolTip == "New Tab (⌘Y)"
                && plus?.toolTip == "New tab (⌘Y)" && app.sidebar.rootView.shortcuts["palette.toggle"]?.display == "⇧⌘P" && openedByNewKey && row == "⌘Y",
              "oneTab=\(oneTabAgain) pill=\(bar.searchButton.hint) tip=\(bar.newTabButton.toolTip ?? "-") plus=\(plus?.toolTip ?? "-") opened=\(openedByNewKey) row=\(row ?? "-")")
        resetAll()

        let moved = await record("tab.new", 2, "d", [.command])
        let said = line("tab.new"), shape = (tabs(), ws.groups.count)
        command("d", in: window)
        let opensTab = await wait(3) { tabs() == shape.0 + 1 }
        let noSplit = ws.groups.count == shape.1
        check("recording a key another command has moves it: ⌘D opens a tab, Split Right has no shortcut and the row says so",
              moved && app.settings.shortcuts == ["tab.new": "cmd+d", "pane.splitRight": ""] && said.hasPrefix("Was Split Right.") && menuKey("pane.splitRight") == "none"
                && opensTab && noSplit, "saved=\(app.settings.shortcuts) row=\(said) tab=\(opensTab) noSplit=\(noSplit)")
        let oneTabAfterMove = await closeExtraTab("keys-moved")
        resetAll()

        // ⌘Q while recording must be taken by the recorder: if it were not, the app would quit here.
        section.beginRecording("tab.next")
        post(12, chars: "q", flags: [.command], in: settings)
        let refused = await wait(3) { section.note?.text == "⌘Q is kept for Quit Termspace." }
        let stillRecording = section.recording == "tab.next" && app.settings.shortcuts.isEmpty
        post(15, chars: "\u{12}", unmodified: "r", flags: [.control], in: settings)
        let flagged = await wait(3) { section.recording == nil && app.settings.shortcuts == ["tab.next": "ctrl+r"] }
        check("a fixed key is refused with its owner's name and recording goes on; a terminal key is saved with a warning",
              oneTabAfterMove && refused && stillRecording && flagged && line("tab.next").hasPrefix("Programs in the terminal use this key."),
              "oneTab=\(oneTabAfterMove) refused=\(refused) recording=\(stillRecording) saved=\(app.settings.shortcuts) row=\(line("tab.next"))")

        section.beginRecording("tab.close")
        post(53, chars: "\u{1b}", in: settings) // Esc
        let cancelled = await wait(3) { section.recording == nil }
        let unchanged = app.settings.shortcuts["tab.close"] == nil
        section.beginRecording("tab.close")
        post(51, chars: "\u{7f}", in: settings) // Delete
        let cleared = await wait(3) { section.recording == nil && app.settings.shortcuts["tab.close"] == "" }
        app.applySettings()
        let noKey = menuKey("tab.close")
        section.reset("tab.close")
        app.applySettings()
        check("while recording, Esc cancels and Delete removes the shortcut; Reset puts the default back",
              cancelled && unchanged && cleared && noKey == "none" && app.settings.shortcuts["tab.close"] == nil && menuKey("tab.close") == "⌘W",
              "esc=\(cancelled && unchanged) delete=\(cleared) menu \(noKey)→\(menuKey("tab.close"))")

        // A shortcut without ⌘: the menu still gets the key before the program in the terminal.
        // And its partner with Shift: Tab with Shift arrives as a character of its own (U+0019).
        let recordedControl = await record("tab.next", 48, "\t", [.control])
        let recordedBack = await record("tab.previous", 48, "\u{19}", [.control, .shift])
        // Three tabs (`a`, `extra`, `third`, the keyboard in the last), so that next and previous
        // lead to different tabs: next wraps round to `a`, and previous from there to `third`.
        let extra = ws.addTab()
        if let extra { _ = await prompt(extra); _ = await shellPID("keys-control-tab", in: window) }
        let third = ws.addTab()
        if let third { _ = await prompt(third); _ = await shellPID("keys-control-tab-3", in: window) }
        let order = ws.groups.first?.tabs.map { $0 === a ? "a" : $0 === extra ? "extra" : $0 === third ? "third" : "?" } ?? []
        post(48, chars: "\t", flags: [.control], in: window)
        let wentToNext = await wait(3) { order == ["a", "extra", "third"] && keyboardInA() }
        post(48, chars: "\u{19}", flags: [.control, .shift], in: window)
        let wentBack = await wait(3) { third != nil && ws.focusedTab === third && window.firstResponder === third?.surface }
        check("a recorded shortcut with ⌃ and no ⌘ works while the terminal has the keyboard (⌃Tab goes to the next tab)",
              recordedControl && recordedBack && app.settings.shortcuts == ["tab.next": "ctrl+tab", "tab.previous": "ctrl+shift+tab"]
                && menuKey("tab.next") == "⌃⇥" && menuKey("tab.previous") == "⌃⇧⇥" && wentToNext && wentBack,
              "saved=\(app.settings.shortcuts) menu=\(menuKey("tab.next")) \(menuKey("tab.previous")) tabs=\(order) next=\(wentToNext) back=\(wentBack)")
        if let extra { ws.close(extra, force: true) }
        if let third { ws.close(third, force: true) }
        _ = await wait(3) { tabs() == 1 && keyboardInA() && TerminalSurfaceView.pendingFrees == 0 }
        resetAll()

        // A refused key's reason, still under its row when the window closes, is gone when it opens again.
        section.beginRecording("tab.next")
        post(12, chars: "q", flags: [.command], in: settings)
        let reason = await wait(3) { section.host.rootView.note != nil }
        post(53, chars: "\u{1b}", in: settings) // Esc
        _ = await wait(3) { section.recording == nil }

        // Through all of it the keyboard stayed where it was: recording uses no text field.
        let stayed = keyboardInA() && section.recording == nil
        click(at: NSPoint(x: SettingsTabs.center(of: .appearance, width: paneTabs.bounds.width), y: paneTabs.bounds.midY), of: paneTabs, in: settings)
        let general = await wait(3) { !section.showsShortcuts && settings.contentView === app.settingsWindow.host && app.settingsWindow.pane == .appearance }
        settings.close()
        let noteGone = section.host.rootView.note == nil
        let typed = await runInShell("echo KEYS_$((6*7)) > '\(d)/keys-after.txt'", expecting: "keys-after.txt", in: window)
        check("recording never took the keyboard from the terminal; afterwards the defaults are back and typing reaches the shell; a row's note is gone once the window closes",
              stayed && general && reason && noteGone && typed == "KEYS_42" && app.settings.shortcuts.isEmpty && menuKey("tab.new") == "⌘T" && bar.searchButton.hint == "⌘/",
              "stayed=\(stayed) general=\(general) note=\(reason)→\(!noteGone) typed=\(typed ?? "no file") saved=\(app.settings.shortcuts) menu=\(menuKey("tab.new")) pill=\(bar.searchButton.hint)")
        type("clear\r", in: window)
    }

    /// Milestone items 3–5: split, focus, divider, tab strip, tab move, close and cleanup.
    func runPanes(window: NSWindow, ws: WorkspaceController, a: Tab) async {
        let d = dir.path
        let pidA = await shellPID("A", in: window)

        command("d", in: window)
        let split = await wait(3) { ws.groups.count == 2 }
        check("Cmd+D splits into two pane groups", split, "groups=\(ws.groups.count)")
        guard split, let b = ws.focusedTab, b !== a else { check("the new pane is the focused tab", false); return }
        check("the new pane has keyboard focus", window.firstResponder === b.surface)
        _ = await prompt(b)
        let pidB = await shellPID("B", in: window)
        check("typing goes to the focused right pane", pidA != nil && pidB != nil && pidB != pidA, "A=\(pidA ?? "-") B=\(pidB ?? "-")")

        arrow(0x7B, NSLeftArrowFunctionKey, [.command, .option], in: window)
        let leftFocused = await wait(3) { ws.focusedTab === a && window.firstResponder === a.surface }
        check("Cmd+Option+← moves focus to the left pane", leftFocused)
        let pidA2 = await runInShell("echo $$ > '\(d)/pidA2.txt'", expecting: "pidA2.txt", in: window)
        check("typing goes to the left pane after the focus change", pidA != nil && pidA2 == pidA, "A2=\(pidA2 ?? "-")")

        // Divider: a real mouse drag through the event queue (NSSplitView's own tracking loop).
        if let container = ws.rootView.subviews.first as? SplitContainer {
            let sizeBefore = await runInShell("stty size > '\(d)/size1.txt'", expecting: "size1.txt", in: window)
            let before = container.dividerPosition
            let p = container.convert(NSPoint(x: before + container.dividerThickness / 2, y: container.bounds.midY), to: nil)
            // 120 pt: within the split's 0.25-0.75 range from the middle, at the layout's default widths.
            for (kind, dx) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, 60.0), (.leftMouseDragged, 120.0), (.leftMouseUp, 120.0)] {
                if let ev = NSEvent.mouseEvent(with: kind, location: NSPoint(x: p.x + dx, y: p.y), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1) {
                    NSApp.postEvent(ev, atStart: false)
                }
            }
            let moved = await wait(3) { abs(container.dividerPosition - before - 120) < 8 }
            check("dragging the divider resizes the panes", moved,
                  "before=\(Int(before)) after=\(Int(container.dividerPosition)) ratio=\(String(format: "%.2f", container.split.ratio))")
            try? await Task.sleep(for: .milliseconds(300))
            let sizeAfter = await runInShell("stty size > '\(d)/size2.txt'", expecting: "size2.txt", in: window)
            let cols = { (s: String?) in Int(s?.split(separator: " ").last ?? "") ?? 0 }
            check("the left terminal gets more columns after the drag", cols(sizeBefore) > 0 && cols(sizeAfter) > cols(sizeBefore),
                  "rows cols before=\(sizeBefore ?? "-") after=\(sizeAfter ?? "-")")
        } else {
            check("dragging the divider resizes the panes", false, "no split container")
            check("the left terminal gets more columns after the drag", false, "no split container")
        }

        // Tab strip with the mouse: "+" adds a tab (which rebuilds the split tree; terminals that
        // stay must not leave the window), a click selects, × closes an idle tab without asking.
        let ratioBefore = (ws.rootView.subviews.first as? SplitContainer)?.split.ratio
        let strip = ws.view(for: ws.groups[0]).flatMap { Self.views(TabStripView.self, in: $0).first }
        click(strip?.subviews.compactMap { $0 as? NSButton }.first, in: window)
        let added = await wait(3) { ws.groups[0].tabs.count == 2 }
        let extra = ws.groups[0].tabs.last
        check("clicking + adds a tab to that group and focuses it", added && extra != nil && ws.focusedTab === extra && window.firstResponder === extra?.surface,
              "tabs=\(ws.groups[0].tabs.count)")
        check("rebuilds keep the other terminals in the window", a.surface.windowDetachCount == 0 && b.surface.windowDetachCount == 0,
              "detaches A=\(a.surface.windowDetachCount) B=\(b.surface.windowDetachCount)")
        let ratioAfter = (ws.rootView.subviews.first as? SplitContainer)?.split.ratio
        check("a rebuild keeps the divider ratio", ratioBefore != nil && ratioAfter == ratioBefore,
              "before=\(ratioBefore.map { String(format: "%.3f", $0) } ?? "-") after=\(ratioAfter.map { String(format: "%.3f", $0) } ?? "-")")
        if let extra {
            _ = await prompt(extra)
            _ = await shellPID("extra", in: window)
            try? await Task.sleep(for: .milliseconds(500))
            note("windowPicture", save(windowImage(window, surfaces: ws.groups.compactMap { $0.selected?.surface }), "window-split.png") ? "window-split.png" : "failed")
            click(tabItem(a, ws), in: window)
            let selected = await wait(3) { ws.groups[0].selected === a && window.firstResponder === a.surface && extra.surface.isHidden }
            check("clicking a tab selects it and gives it the keyboard", selected)
            // The shell is idle at a prompt (shell integration tells Ghostty), so no question is asked.
            click(tabItem(extra, ws).flatMap { Self.buttons(in: $0).first }, in: window)
            let closedIdle = await wait(3) { !ws.groups.flatMap(\.tabs).contains { $0 === extra } }
            check("clicking × closes an idle tab without asking", closedIdle && window.attachedSheet == nil, "sheet=\(window.attachedSheet != nil)")
            if window.attachedSheet != nil { confirmSheet(in: window) } // don't let a wrong sheet swallow the rest of the run
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        } else {
            check("clicking a tab selects it and gives it the keyboard", false, "no tab")
            check("clicking × closes an idle tab without asking", false, "no tab")
        }

        // Cmd+T, then `exit`: the shell ends and its tab closes by itself.
        if let a2 = ws.groups.first?.selected { ws.focus(a2) }
        command("t", in: window)
        let opened = await wait(3) { ws.groups[0].tabs.count == 2 }
        let t2 = ws.focusedTab
        check("Cmd+T opens a tab in the focused group", opened && t2 != nil && t2 !== a)
        if opened, let t2 {
            _ = await prompt(t2)
            _ = await shellPID("exit", in: window)
            type("exit\r", in: window)
            let exited = await wait(4) { !ws.groups.flatMap(\.tabs).contains { $0 === t2 } }
            check("`exit` closes the tab", exited && window.attachedSheet == nil, "tabs=\(ws.groups.map(\.tabs.count))")
            if window.attachedSheet != nil { confirmSheet(in: window) }
            _ = await wait(3) { TerminalSurfaceView.pendingFrees == 0 }
        } else {
            check("`exit` closes the tab", false, "no tab")
        }

        // Changing the tree's shape (split down, then close that pane) must keep the outer divider.
        if let outer = ws.rootView.subviews.first as? SplitContainer {
            let s = outer.split, r0 = s.ratio, p0 = outer.dividerPosition
            post(2, chars: "D", flags: [.command, .shift], in: window) // Cmd+Shift+D
            let didSplit = await wait(3) { ws.groups.count == 3 }
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(300))
            let p1 = (ws.rootView.subviews.first as? SplitContainer)?.dividerPosition ?? -1
            let stacked = Self.views(SplitContainer.self, in: ws.rootView).contains { !$0.split.vertical }
            check("Cmd+Shift+D splits down and keeps the outer divider", didSplit && stacked && s.ratio == r0 && abs(p1 - p0) < 1,
                  "stacked=\(stacked) groups=\(ws.groups.count) ratio \(String(format: "%.3f", r0))→\(String(format: "%.3f", s.ratio)) pos \(Int(p0))→\(Int(p1))")
            if didSplit, let down = ws.focusedTab { ws.close(down, force: true) }
            let collapsed = await wait(3) { ws.groups.count == 2 && TerminalSurfaceView.pendingFrees == 0 }
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(300))
            let p2 = (ws.rootView.subviews.first as? SplitContainer)?.dividerPosition ?? -1
            check("closing that pane keeps the outer divider", collapsed && s.ratio == r0 && abs(p2 - p0) < 1,
                  "groups=\(ws.groups.count) ratio=\(String(format: "%.3f", s.ratio)) pos \(Int(p0))→\(Int(p2))")
        } else {
            check("Cmd+Shift+D splits down and keeps the outer divider", false, "no split container")
            check("closing that pane keeps the outer divider", false, "no split container")
        }

        // Move tab B into A's group with ⌃⌘← (same controller path as a drop on a tab strip).
        ws.focus(b)
        _ = await wait(3) { ws.focusedTab === b && window.firstResponder === b.surface }
        let preMove = b.surface.snapshot()
        arrow(0x7B, NSLeftArrowFunctionKey, [.command, .control], in: window)
        let merged = await wait(3) { ws.groups.count == 1 && ws.groups[0].tabs.count == 2 }
        check("⌃⌘← moves the tab into the other group; the empty group closes", merged,
              "groups=\(ws.groups.count) tabs=\(ws.groups.map(\.tabs.count))")
        check("the moved tab is selected and has keyboard focus", ws.focusedTab === b && window.firstResponder === b.surface)
        let pidB2 = await runInShell("echo $$ > '\(d)/pidB2.txt'", expecting: "pidB2.txt", in: window)
        check("the moved tab keeps its shell process (same PID)", pidB != nil && pidB2 == pidB, "before=\(pidB ?? "-") after=\(pidB2 ?? "-")")
        // Must be a frame drawn after the move: new size (the group is wider now) and new content.
        let wantWidth = Int(b.surface.convertToBacking(b.surface.bounds).width)
        let rendered = await wait(3) {
            let f = b.surface.snapshot()
            return f?.width == wantWidth && !Self.sameImage(f, preMove) && Self.inkRatio(f) > 0.0005
        }
        let postFrame = b.surface.snapshot()
        check("the moved tab renders new frames at its new size", rendered,
              "frame \(postFrame?.width ?? 0)px want \(wantWidth)px, before \(preMove?.width ?? 0)px saved=\(save(postFrame, "moved-tab.png"))")

        // Move it out again: past the last group creates a new group beside it.
        arrow(0x7C, NSRightArrowFunctionKey, [.command, .control], in: window)
        let reopened = await wait(3) { ws.groups.count == 2 && ws.focusedTab === b }
        check("⌃⌘→ moves the tab out into a new group", reopened, "groups=\(ws.groups.count)")

        // Cmd+W while something runs: the app must ask first; confirming closes it and ends the job.
        type("sleep 300\r", in: window)
        try? await Task.sleep(for: .milliseconds(700))
        command("w", in: window)
        let asked = await wait(2) { window.attachedSheet != nil }
        check("Cmd+W asks before closing a tab that is running something", asked)
        if asked { confirmSheet(in: window) }
        let closed = await wait(3) { !ws.groups.flatMap(\.tabs).contains { $0 === b } }
        check("confirming closes the tab", closed, "groups=\(ws.groups.count)")
        let pid = pidB.flatMap { pid_t($0) }
        let gone = await wait(3) { pid.map { kill($0, 0) != 0 } ?? false }
        check("the closed tab's shell process exited", gone, "pid=\(pid.map(String.init) ?? "unknown")")

        // Closing a busy tab must not hang the app (confirmed libghostty free/join deadlock).
        let floods: [(String, String, (Tab) -> Bool)] = [
            ("title flood", #"while :; do printf '\e]0;%s\a' $RANDOM; done"#, { $0.titleChanges > 20 }),
            ("bell flood", #"while :; do printf '\a'; done"#, { $0.bellCount > 20 }),
            // `yes` fills the screen with identical lines, so look for those rather than for change.
            ("output flood", "yes", { $0.surface.visibleText().split(separator: "\n").filter { $0 == "y" }.count > 10 }),
            // What zsh does when a hangup catches it mid-print (seen once in the title flood): on
            // its way out it rejoins `login`'s process group, hands that group the terminal, and
            // then hangs. The next hangup ends `login`, the terminal's child, and the survivor
            // is left with nothing attached. This stand-in does the same on purpose.
            ("a job that outlives its hangup", "perl '\(d)/survivor.pl' '\(d)/survivor.pid'",
             { _ in FileManager.default.fileExists(atPath: "\(d)/survivor.pid") }),
        ]
        try? #"""
        use POSIX;
        open(my $f, '>', $ARGV[0]); print $f "$$\n"; close $f;   # first: the runner asks for this file
        my $login = `ps -o ppid= -p @{[getppid()]}` + 0;   # the parent's parent
        $SIG{TTOU} = 'IGNORE';
        $SIG{HUP} = sub { $SIG{HUP} = 'IGNORE'; setpgid(0, $login); tcsetpgrp(0, $login); };
        sleep 1 for 1..180;   # never forever: a failed run must not leave this behind for good
        """#.write(toFile: "\(d)/survivor.pl", atomically: true, encoding: .utf8)
        for (name, cmd, running) in floods {
            guard let t = ws.addTab() else {
                for c in [" is running before the close", ": closing returns quickly", ": the terminal is freed afterwards", ": its shell process is gone"] { check("\(name)\(c)", false, "addTab failed") }
                continue
            }
            _ = await prompt(t)
            let shell = await shellPID(name.replacingOccurrences(of: " ", with: "-"), in: window).flatMap { pid_t($0) }
            let titles0 = t.titleChanges, bells0 = t.bellCount
            type(cmd + "\r", in: window)
            try? await Task.sleep(for: .milliseconds(1200))
            let live = await wait(2) { running(t) }
            check("\(name) is running before the close", live, "titles +\(t.titleChanges - titles0) bells +\(t.bellCount - bells0)")
            // For the survivor, take the timed kill out of the picture, so the run does not depend
            // on which comes first: only the sweep at the free can end it.
            let survivor = cmd.hasPrefix("perl")
            if survivor { TerminalSurfaceView.hangupGrace = 60 }
            defer { TerminalSurfaceView.hangupGrace = 0.3 }
            let pendingBefore = TerminalSurfaceView.pendingFrees // not 0: an earlier tab is still waiting to be freed
            let start = Date()
            ws.close(t, force: true)
            let secs = Date().timeIntervalSince(start)
            check("\(name): closing returns quickly", secs < 0.25, String(format: "%.3f s", secs))
            let freed = await wait(4) { TerminalSurfaceView.pendingFrees == 0 }
            check("\(name): the terminal is freed afterwards", freed, String(format: "%.2f s after close", Date().timeIntervalSince(start)) + ", \(pendingBefore) waiting before it")
            let job = survivor ? (try? String(contentsOfFile: "\(d)/survivor.pid", encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } : nil
            let ended = await wait(3) { (shell.map { kill($0, 0) != 0 } ?? false) && (!survivor || (job.map { kill($0, 0) != 0 } ?? false)) }
            check("\(name): its shell process is gone", ended,
                  "shell=\(shell.map(String.init) ?? "unknown")\(survivor ? " job=\(job.map(String.init) ?? "unknown")" : "")")
        }

        // After all the synthetic mouse events: a background run must still be behind the user's
        // windows and must not have taken focus; a --front run is frontmost by design.
        let front = ProcessInfo.processInfo.environment["TERMSPACE_FRONT"] != nil
        let behind = Self.isBehindAllNormalWindows(window)
        check(front ? "the front run is the active app" : "the background run stayed behind other windows and took no focus",
              front ? NSApp.isActive : behind && !window.isKeyWindow && !NSApp.isActive,
              "behindAll=\(behind) key=\(window.isKeyWindow) appActive=\(NSApp.isActive) level=\(window.level.rawValue)")
    }

    /// After the report is final: `exit` in the last tab must quit the app by itself. If the app is
    /// still here 6 s later, that is recorded for the runner (the caller then terminates).
    /// `withSurvivor`: instead of `exit`, the last tab is closed while a job that outlives its
    /// hangup runs in it. The app then quits in the same turn as the close, so only the sweep at
    /// quit can end that job; the runner checks that none of these jobs is left.
    func exitLastTab(app: AppDelegate, withSurvivor: Bool = false) async {
        app.testQuitProbe = nil // this quit is a real one
        // Every window but the first goes first, without asking (a copy: each leaves the list).
        for w in Array(app.windows.dropFirst()) { w.closeAll() }
        _ = await wait(3) { app.windows.count == 1 }
        if let first = app.windows.first { await bringToFront(first, app: app) }
        let store = app.store!, window = app.window!
        for other in store.all where other !== store.current { store.close(other, force: true) }
        _ = await wait(3) { store.all.count == 1 }
        let ws = store.current
        for t in ws.groups.flatMap(\.tabs).dropFirst() { ws.close(t, force: true) }
        _ = await wait(3) { ws.groups.flatMap(\.tabs).count == 1 }
        guard let last = ws.groups.first?.selected else { return }
        ws.focus(last)
        if withSurvivor {
            // The tab's own shell ignores hangups (and so does what it starts), runs one command
            // and has a second waiting: ending the first lets the shell go on to the second, and
            // the quit must end that too. The script's path is only there for the runner to find
            // these processes by.
            let started = dir.appendingPathComponent("quit-job.started")
            let job = "perl -e 'open F,\">\",$ARGV[1]; close F; sleep 60' '\(dir.path)/survivor.pl' '\(started.path)'"
            type("trap '' HUP; \(job); exec \(job)\r", in: window)
            // Only once the job runs (under a shell that already ignores hangups) is there something to test.
            guard await wait(5, { FileManager.default.fileExists(atPath: started.path) }) else { return }
            try? "armed".write(to: dir.appendingPathComponent("lasttab.txt"), atomically: true, encoding: .utf8)
            ws.close(last, force: true) // the app quits inside this call
            try? await Task.sleep(for: .seconds(6))
            try? "the app did not quit after its last tab was closed".write(to: dir.appendingPathComponent("lasttab.txt"), atomically: true, encoding: .utf8)
            return
        }
        try? "armed".write(to: dir.appendingPathComponent("lasttab.txt"), atomically: true, encoding: .utf8)
        type("exit\r", in: window)
        try? await Task.sleep(for: .seconds(6))
        try? "the app did not quit after the last tab's shell exited".write(to: dir.appendingPathComponent("lasttab.txt"), atomically: true, encoding: .utf8)
    }
}

/// A branch reader a test can hold up: `take` notes the answer of the moment, then waits to be
/// released before it hands it over, as a read on a slow disk would.
final class SlowAnswer: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var value = "", taken = 0
    func set(_ new: String) { lock.withLock { value = new } }
    /// A read has looked and is waiting.
    var waiting: Bool { lock.withLock { taken > 0 } }
    func take() -> String? {
        let seen = lock.withLock { taken += 1; return value }
        gate.wait()
        return seen
    }
    func release() { gate.signal() }
}
