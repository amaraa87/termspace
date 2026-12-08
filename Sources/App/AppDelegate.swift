import AppKit
import TerminalAdapter

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) var runtime: TerminalRuntime!
    /// Every window, in the order they were opened (the Window menu numbers them so).
    private(set) var windows: [TerminalWindow] = []
    /// The window the user is in. Menu commands, the self-test and Perf reach its parts through
    /// the forwarders below and `workspace`. Kept, never read live from AppKit, so a timer or a
    /// redraw can't jump to another window: it changes when a window becomes key, when a command
    /// is dispatched (`routeToFront`), when a window is brought forward, when a window's own
    /// button is clicked, and when the one in front closes.
    var front: TerminalWindow! {
        didSet {
            guard front !== oldValue, let front else { return }
            rebuildWorkspaceMenu(front.store)
            rebuildWindowMenu()
            front.workspace?.lookedAt() // what is now being looked at loses its mark
            if oldValue != nil { scheduleSave() } // the file names the window in front
        }
    }
    var window: NSWindow! { front?.window }
    var store: WorkspaceStore! { front?.store }
    /// Every window's workspaces. Anything app-wide (the AI sessions' look, the quit question's
    /// count, saving, the Dock badge) goes through this and `allTabs`, never `store` alone.
    var allStores: [WorkspaceStore] { windows.map(\.store) }
    /// Every tab of every workspace of every window.
    var allTabs: [Tab] { allStores.flatMap { $0.all.flatMap { $0.groups.flatMap(\.tabs) } } }
    /// The workspace on screen. Menu commands act on it.
    var workspace: WorkspaceController! { store?.current }
    var content: WindowContentView! { front?.content }
    var sidebar: SidebarHost! { front?.sidebar }
    var inspector: InspectorHost! { front?.inspector }
    var inspectorWidths: [String: Double] { front.inspectorWidths }
    var pinnedTabID: UUID? { front?.pinnedTabID }
    var testPreview: Bool { get { front.testPreview } set { front.testPreview = newValue } }
    var sessions: ClaudeSessionMonitor! { front?.sessions }
    /// Claude Code's folders, for every window's session monitor and for the AI sessions' look
    /// (so that never depends on which window is in front). Test and measurement runs have none
    /// until a test names its own.
    var claudeFolders: [URL] = [] { didSet { windows.forEach { $0.sessions.folders = claudeFolders } } }
    /// False in test and measurement runs, which never read the user's Claude Code folders.
    private var readsClaudeFolders = false
    /// Claude Code's own token counters, received on this Mac while Settings has local usage
    /// telemetry on (Telemetry.swift); nil while it is off, could not start, or was already set up
    /// elsewhere when switched on (set up there later, it keeps running for the terminals it serves).
    private(set) var telemetry: TelemetryReceiver?
    /// Receivers switched off since launch. Each keeps its port, refusing what still comes in, until
    /// the app quits: terminals that were given that port still send there, and no other program
    /// may take it.
    // ponytail: one port per switch-off, kept until quit; reuse one if anyone toggles it hundreds of times.
    private var retiredTelemetry: [TelemetryReceiver] = []
    /// What it last published, by Claude Code session id.
    private(set) var telemetryUsage: [String: TelemetryUsage] = [:]
    /// Where Claude Code telemetry is already set up: new terminals then get none of our variables.
    private(set) var telemetryConflict: TelemetryState?
    /// Measurement runs never start the receiver; a self-test switches it on through Settings.
    private(set) var telemetryAllowed = false
    /// Where that check reads Claude Code's settings (the home folder's `.claude*`) and its managed
    /// settings. nil: none are read (a self-test or measurement run, until a check gives it fixtures).
    var telemetrySettingsRoot: (home: URL, managed: URL)?
    /// A timer's look at those settings is running off the main thread.
    private var telemetryLooking = false
    /// What every new terminal gets, without telemetry's variables.
    private var baseEnvironment: [String: String] = [:]
    var testSessionPIDs: [pid_t]? { get { front.testSessionPIDs } set { front.testSessionPIDs = newValue } }
    private var sessionTimer: Timer?
    var testGitDirectory: String? { get { front.testGitDirectory } set { front.testGitDirectory = newValue } }
    private var timerTicks = 0
    /// The look at every tab's AI session that is running off the main thread (one at a time).
    private var aiScan: Task<Void, Never>?
    /// Counts the looks at the AI sessions, so one that ends after a newer one began (a capture at
    /// quit or power-off) is dropped.
    private var aiLooks = 0
    /// Where Claude Code's status line, in each terminal, leaves what it was told (see ClaudeCode.swift).
    private(set) var statusFolder: StatusFolder!
    /// Where the app keeps its own files. A test or measurement run uses its own folder instead,
    /// so it neither reads nor changes the user's.
    private(set) var supportFolder: URL!
    /// The Claude Code sheet while it is up (it owns its buttons' actions).
    private(set) var claudeCodeSheet: ClaudeCodeSheet?
    /// New Task's and Remove Task's sheets while they are up (the self-test drives them).
    private(set) var newTaskSheet: NewTaskSheet?
    private(set) var removeTaskSheet: RemoveTaskSheet?
    var palette: CommandPaletteController! { front?.palette }
    var toasts: ToastPresenter { front.toasts }
    let notifier = SystemNotifier()
    /// Where the arrangement is kept between launches. nil = neither read nor written: test and
    /// measurement runs, unless they name a file of their own (TERMSPACE_LAYOUT_FILE).
    private(set) var layoutFile: URL?
    /// The save asked for by a change, until it runs. A save made directly (power-off, quit) cancels it.
    private var pendingSave: Task<Void, Never>?
    /// Saves of the arrangement queued on `fileWrites` whose outcome has not come back yet.
    private var layoutWritesOut = 0
    /// Self-test only: a save is still to come.
    var savePending: Bool { pendingSave != nil || layoutWritesOut > 0 }
    /// The bytes last written to `layoutFile`, so an unchanged arrangement is not written again.
    private var lastSavedLayout: Data?
    /// A failed save was reported; the next is not, until a save works again.
    private var saveFailureShown = false
    /// The tab id of that report: one fixed id, so a second report takes the first one's place.
    private static let saveFailureToastTab = UUID()
    /// How the last run ended, as this launch found it.
    private var lastRun = LaunchMarker.LastRun.clean
    /// Self-test only: told whether a quit would ask, and the quit is cancelled.
    var testQuitProbe: ((Bool) -> Void)?
    /// Self-test only: shown a workspace right after it left its window, before another takes it.
    var testMoveProbe: ((TerminalWindow, WorkspaceController) -> Void)?
    /// What the user chose in Settings.
    private(set) var settings = AppSettings()
    /// Where the settings are kept. nil = neither read nor written: test and measurement runs,
    /// unless they name a file of their own (TERMSPACE_SETTINGS_FILE).
    private var settingsFile: URL?
    /// Appended to every generated config (test and measurement runs switch vsync off).
    private var configExtra = ""
    private var settingsApplyScheduled = false
    private var systemAppearanceObservation: NSKeyValueObservation?
    private var themesDirectory: URL { Bundle.main.resourceURL!.appendingPathComponent("ghostty/themes") }
    /// Made the first time it is asked for; the window reads its theme list when first shown.
    private(set) lazy var settingsWindow: SettingsWindowController = {
        let controller = SettingsWindowController(settings: settings, themesDirectory: themesDirectory)
        controller.claudeFolders = claudeFolders
        controller.onChange = { [weak self] in self?.settingsChanged($0) }
        // The search field may have had the keyboard: back to the terminal.
        controller.onClose = { [weak self] in
            if let self, let tab = self.workspace.focusedTab { self.workspace.focus(tab) }
        }
        return controller
    }()
    var skipQuitConfirmation = false
    /// Test and measurement runs that keep their windows behind every other app's and never take
    /// focus (not with scripts/selftest.sh --front).
    private var keepsBehind = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let selfTest = SelfTest.requestedDir
        let perf = Perf.requestedDir
        // Test/measurement runs: no user rc files, render while the screen is locked, no modals.
        let headless = selfTest != nil || perf != nil
        // The app's own folder: settings, the saved layout, the generated terminal config, the
        // Claude Code plugin copy and its status. A test or measurement run keeps all of that
        // with its other files and never touches the folder of the app it launched.
        supportFolder = selfTest ?? perf ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Termspace")
        // One normal copy at a time (see `InstanceLock`): opened again, the app that is already
        // running comes forward. Before anything is read: loading can move a file aside.
        if !headless, let holder = InstanceLock.take(in: supportFolder).holder {
            // The number in the lock file can be a moment old (the copy that took the lock has
            // not written its own yet), so it counts only for a running copy of this app.
            let copies = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .filter { $0 != NSRunningApplication.current }
            (copies.first { $0.processIdentifier == holder } ?? copies.first)?.activate()
            exit(0)
        }
        // After the lock: a second copy that just hands over never touches the marker.
        lastRun = LaunchMarker.began(in: supportFolder)
        // Self-test: the normal launch path (login shell + Ghostty shell integration), but with an
        // empty ZDOTDIR so the user's rc files don't run. It must be in the process environment
        // before ghostty_init: Ghostty's zsh integration saves and restores an inherited ZDOTDIR,
        // whereas per-terminal variables are applied after it and would switch integration off.
        if let dir = selfTest {
            let zdot = dir.appendingPathComponent("zdotdir")
            try? FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: true)
            // A .zshrc keeps zsh from starting its new-user wizard. Its one line puts stubs named
            // claude and codex first on PATH (after /etc/zprofile's path_helper, which would put
            // Homebrew's folder ahead of an inherited PATH): should a test ever leave a bare
            // `claude` or `codex` to run, the user's real one never starts. A stub writes
            // `real-ai-ran.txt` and fails; the runner fails the run when that file is there. A recorder
            // named ssh sits beside them: a bare `ssh` in a test shell writes `plain-ssh.txt` and
            // reaches no server.
            let stubs = SelfTest.installAIStubs(in: dir)
            SelfTest.installSSHStub(in: dir, stubs: stubs) // and a recorder named ssh, for the checks of a typed ssh
            try? "# Termspace self-test: no rc files, only the stubs for claude, codex and ssh\nPATH=\(AIResume.shellQuoted(stubs)):$PATH\n"
                .write(to: zdot.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
            setenv("ZDOTDIR", zdot.path, 1)
            setenv("PATH", stubs + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"), 1) // for any other shell
            for name in ["ssh-args.txt", "claude-args.txt", "codex-args.txt"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
            SSH.path = SelfTest.installFakeSSH(in: dir)
            // Before the store: a restored tab's resume line names the program.
            (AIResume.claude, AIResume.codex) = SelfTest.installFakeAI(in: dir)
        }
        if let path = ProcessInfo.processInfo.environment["TERMSPACE_SETTINGS_FILE"] {
            settingsFile = URL(fileURLWithPath: path)
        } else if !headless {
            settingsFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Termspace").appendingPathComponent("settings.json")
        }
        if let settingsFile { settings = AppSettings.load(from: settingsFile) }
        Palette.current = chromeForSettings // before any view copies a colour
        Shortcuts.current = Shortcuts.resolved(settings.shortcuts) // before the menu and any tooltip are made
        if headless { configExtra = "window-vsync = false\n" }
        do {
            try TerminalRuntime.bootstrap(resourcesDir: Bundle.main.resourceURL!.appendingPathComponent("ghostty"))
            if headless { TerminalSurfaceView.ignoreWindowOcclusion = true; TerminalSurfaceView.assumeAppActive = true }
            runtime = try TerminalRuntime(configFile: try GhosttyConfigFile.write(settings, in: supportFolder, themesDirectory: themesDirectory, extra: configExtra),
                                          dark: settings.isDark)
        } catch {
            fatal("Could not start the terminal engine: \(error)")
        }
        NSApp.mainMenu = MainMenu.build(target: self)

        // Appearance "System": when the Mac switches between light and dark, the terminals and
        // the app's own colours follow.
        systemAppearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated {
                // Not before the window's parts exist: this is set up early in the launch, and
                // `applyChrome` reaches for the palette and the content view.
                guard let self, self.palette != nil else { return }
                self.runtime.setColorScheme(dark: self.settings.isDark)
                self.applyChrome()
            }
        }

        // Perf keeps the plain `zsh -f` it documents; the self-test uses the login shell.
        if let path = ProcessInfo.processInfo.environment["TERMSPACE_LAYOUT_FILE"] {
            layoutFile = URL(fileURLWithPath: path)
        } else if !headless {
            layoutFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Termspace").appendingPathComponent("layouts.json")
        }
        // Every terminal learns this folder (TERMSPACE_STATUS_DIR) and its own tab id. It is
        // emptied at each launch.
        statusFolder = StatusFolder(base: supportFolder.appendingPathComponent("claude-status"))
        // A plugin copy the user installed earlier follows the app. That reaches the status line at
        // once; the hooks run from Claude Code's cache and follow at `claude plugin update`, once
        // plugin.json's version is raised (ClaudeCodeIntegration.install). Not in test runs: there
        // only the Install command copies.
        let bundledPlugin = Bundle.main.resourceURL!.appendingPathComponent("claude-code")
        let installedPlugin = supportFolder.appendingPathComponent("claude-code")
        var pluginNotice: (title: String, body: String)?
        if !headless, ClaudeCodeIntegration.needsUpdate(bundled: bundledPlugin, installed: installedPlugin) {
            let old = ClaudeCodeIntegration.version(ofPluginAt: installedPlugin)
            do {
                _ = try ClaudeCodeIntegration.install(from: bundledPlugin, to: supportFolder)
                pluginNotice = ClaudeCodeIntegration.updateNotice(from: old, to: ClaudeCodeIntegration.version(ofPluginAt: bundledPlugin),
                                                                  registered: ClaudeCodeIntegration.isRegistered(in: TelemetryEnvironment.settingsFolders(
                                                                      home: FileManager.default.homeDirectoryForCurrentUser, inherited: ProcessInfo.processInfo.environment)))
            } catch { NSLog("[Termspace] could not update the installed Claude Code plugin: %@", "\(error)") }
        }
        baseEnvironment = ["TERMSPACE_STATUS_DIR": statusFolder.url.path]
        if selfTest != nil { baseEnvironment["TERMSPACE_SELFTEST_TAB"] = "1" }
        // Before the store: the terminals of a saved layout start inside its init, and need the port.
        telemetryAllowed = perf == nil
        if !headless { telemetrySettingsRoot = (FileManager.default.homeDirectoryForCurrentUser, URL(fileURLWithPath: "/Library/Application Support/ClaudeCode", isDirectory: true)) }
        applyTelemetry()
        WorkspaceController.beforeNewTerminal = { [weak self] in
            guard let self else { return nil }
            recheckTelemetry()
            return terminalEnvironment
        }
        let (savedLayout, found) = layoutFile.map(LayoutFile.loadWithNotice) ?? (nil, .none)
        // The session in front of the focused tab moves on while nobody touches the app: look again
        // every 1.5 s. A look is a few system calls and the bytes added to a transcript since the last.
        if perf == nil {
            sessionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.timerTick() }
            }
        }
        // A branch read in the background came back different: the sidebar and the pane headers show it.
        GitBranches.shared.onChange = { [weak self] in
            self?.workspacesChanged()
            self?.refreshPaneHeaders()
        }
        statusFolder.onChange = { [weak self] _ in self?.refreshStatusBar() }
        // Test and measurement runs never ask for notification permission or post to the system.
        notifier.isEnabled = !headless
        notifier.isUnseen = { [weak self] id in
            guard let self, let w = id.flatMap(self.window(holding:)) ?? self.front else { return true }
            return Self.needsSystemNotification(appActive: NSApp.isActive, windowInSight: WorkspaceController.windowInSight(w.window))
        }
        notifier.onActivate = { [weak self] id in
            guard let self, let w = self.window(holding: id) ?? self.front else { return }
            w.window.makeKeyAndOrderFront(nil)
            self.front = w
            NSApp.activate()
            w.store.goToTab(id)
        }
        // A tab counts as looked at only in the window the user is in (one window: always).
        WorkspaceController.isFrontWindow = { [weak self] w in self?.front.map { $0.window === w } ?? true }
        // Our windows are windows, never macOS tabs of one another ("Prefer tabs" in System Settings).
        NSWindow.allowsAutomaticWindowTabbing = false
        // A click that only moved the keyboard between panes never reaches the terminal (nor,
        // perhaps, the inspector's own monitor): it still closes an inspector over the terminals.
        TerminalSurfaceView.onFocusClick = { [weak self] surface in self?.windows.first { $0.window === surface.window }?.content.terminalClicked() }
        keepsBehind = headless && ProcessInfo.processInfo.environment["TERMSPACE_FRONT"] == nil
        // Test and measurement runs never read the user's Claude Code folders (a test names its own).
        readsClaudeFolders = !headless
        claudeFolders = headless ? [] : ClaudeSessions.configFolders()
        // Every saved window comes back where it was, the one that was in front in front. Window 1
        // of a file without frames (an older build's) comes back where its "main" autosave put it.
        // ponytail: a window none of whose terminals could start comes back as a fresh "Workspace 1"
        // instead of being left out; leave it out if that is ever seen.
        let saved = savedLayout?.windows.map { Optional($0) } ?? [nil]
        for (i, place) in saved.enumerated() {
            let w = TerminalWindow(app: self, saved: place)
            if let frame = place?.frame {
                w.place(at: frame)
            } else if i == 0, !headless {
                w.window.setFrameUsingName("main")
            } else if let previous = windows.last {
                cascade(w, from: previous)
            }
            w.noteFrame()
            windows.append(w)
        }
        let restoredTabs = windows.reduce(0) { $0 + $1.store.restoredTabs }
        if let savedLayout, let layoutFile { LayoutFile.keepCopyIfPartlyRestored(savedLayout, restoredTabs: restoredTabs, file: layoutFile) }
        let inFront = windows[savedLayout?.frontIndex ?? 0]
        for w in windows where w !== inFront { show(w) }
        show(inFront) // last: in front of the others
        front = inFront
        // The last run did not quit cleanly, or the arrangement could not be read: a toast in the
        // window in front, never a modal. A tab id of its own, so no tab being looked at dismisses
        // it, and a click on it goes nowhere.
        if let notice = LaunchNotice.text(lastRun: lastRun, layout: found, restored: restoredTabs,
                                          of: savedLayout?.tabCount ?? 0, now: Date()) {
            toasts.show(Toast(id: UUID(), tabID: UUID(), title: notice.title, body: notice.body, lines: 3))
        }
        // Once: the next launch finds the copy current and says nothing.
        if let pluginNotice { toasts.show(Toast(id: UUID(), tabID: UUID(), title: pluginNotice.title, body: pluginNotice.body, lines: 3)) }
        // A log out, restart or shut down was asked for: note every tab's AI session and save now,
        // before macOS ends the app. Only that: no notice comes when another app cancels the log
        // out, so this ends and flags nothing.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.captureAISessionsNow() // first, so the save carries the sessions running now
                self?.applySettings()
                self?.saveLayout()
            }
        }

        if let dir = perf {
            Task { @MainActor in
                await Perf.run(app: self, dir: dir)
                self.skipQuitConfirmation = true
                NSApp.terminate(nil)
            }
        } else if let dir = selfTest {
            let test = SelfTest(dir: dir)
            // The runner's second launch: only checks that the saved arrangement came back.
            let restoring = ProcessInfo.processInfo.environment["TERMSPACE_SELFTEST_RESTORE"] != nil
            Task { @MainActor in
                if restoring {
                    await test.runRestored(app: self)
                    test.finish(expected: SelfTest.expectedRestoreChecks)
                } else {
                    await test.runAll(app: self)
                    test.finish()
                }
                // Last: the final tab ends and the app must quit by itself. The first launch closes
                // it under a job that outlives its hangup; the second types `exit`.
                await test.exitLastTab(app: self, withSurvivor: !restoring)
                self.skipQuitConfirmation = true
                NSApp.terminate(nil)
            }
        }
    }

    /// One tick of the session timer: every window's looks, then the app-wide ones.
    func timerTick() {
        timerTicks += 1
        for w in windows { w.tick(timerTicks) }
        // Every tab's AI session, about every 10 s (a crash loses at most that much).
        if timerTicks % 7 == 0, aiScan == nil { Task { await scanAISessions() } }
        recheckTelemetryAside()
        refreshStatusBar() // every window's, and its inspector: their clocks move on even while the session does not
    }

    // MARK: Windows

    /// Shows a window that is ready. Which tab gets the keyboard is settled before the window
    /// shows: a window that appears while nothing holds the keyboard gives it to its first
    /// terminal (AppKit's choice), the workspace takes a terminal getting the keyboard for the
    /// user's choice, and a restored window would forget which pane had it. Test and measurement
    /// runs stay behind whatever the user is working in and never take focus, unless asked to run
    /// frontmost (scripts/selftest.sh --front).
    private func show(_ w: TerminalWindow) {
        let startTab = w.workspace.focusedTab
        if keepsBehind {
            // One level below normal windows: the run's synthetic mouse-downs make AppKit order the
            // window front, and at this level "front" is still behind every other app's windows.
            w.window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
            w.window.orderBack(nil)
            if let startTab { w.workspace.focus(startTab) }
        } else {
            w.window.makeKeyAndOrderFront(nil)
            if let startTab { w.workspace.focus(startTab) }
            NSApp.activate()
        }
    }

    /// Puts `w` a step below and to the right of `previous`, at its size.
    private func cascade(_ w: TerminalWindow, from previous: TerminalWindow) {
        // A full-screen window's frame is the whole display: the new one then stays centred.
        guard !previous.window.styleMask.contains(.fullScreen) else { return }
        let f = previous.window.frame
        w.window.setFrame(f, display: false)
        _ = w.window.cascadeTopLeft(from: NSPoint(x: f.minX + 24, y: f.maxY - 24))
    }

    /// Shell › New Window: one workspace in the home folder, cascaded from the window in front,
    /// which it becomes. It takes a copy of that window's default layout for new workspaces, and
    /// its first workspace opens in it (one shell without one; also when the layout can't start).
    @objc func newWindow(_ sender: Any?) {
        let w = TerminalWindow(app: self, saved: front?.store.newWorkspaceLayout.map {
            SavedWindow(frame: nil, workspaces: [SavedWorkspace(name: "Workspace 1", root: $0.root)], current: 0, newWorkspaceLayout: $0)
        })
        if let front { cascade(w, from: front) }
        w.noteFrame()
        windows.append(w)
        show(w)
        front = w
        scheduleSave()
    }

    /// Workspace (and Window) › Move Workspace to New Window: the workspace on screen leaves the
    /// window in front for a new one, cascaded from it, which comes to the front. Its terminals
    /// move as they are: nothing restarts, and the new window starts no shell. Off while the
    /// window has no other workspace (`validateMenuItem`).
    @objc func moveWorkspaceToNewWindow(_ sender: Any?) {
        guard let from = front else { return }
        // Its name being typed in the sidebar is kept while it is still in this window's list.
        if from.sidebar.renaming == from.store.current.id { from.sidebar.commitRename() }
        guard let ws = from.store.detach(from.store.current) else { return }
        testMoveProbe?(from, ws)
        from.workspaceLeft(ws)
        let w = TerminalWindow(app: self, adopting: ws)
        cascade(w, from: from)
        w.noteFrame()
        windows.append(w)
        w.store.newWorkspaceLayout = from.store.newWorkspaceLayout // a copy: each window changes its own
        show(w)
        front = w
        // Every count above ran while its tabs were in no listed window: count them again now.
        updateBadge()
        refreshStatusBar()
        scheduleSave()
    }

    /// Window › Close Window: as the window's close button. With the palette, Settings or its
    /// colour panel in front it closes that, as the other Close commands do.
    @objc func closeWindow(_ sender: Any?) { if !closeWhatIsInFront() { front?.window.performClose(nil) } }

    /// A window's item in the Window menu.
    @objc func selectWindow(_ sender: NSMenuItem) {
        if windows.indices.contains(sender.tag) { bringForward(windows[sender.tag]) }
    }

    /// A window comes forward and is the one commands act on.
    func bringForward(_ w: TerminalWindow) {
        w.window.makeKeyAndOrderFront(nil)
        front = w
    }

    /// Still one of the app's windows (a closed one is gone from `windows`).
    func isOpen(_ w: TerminalWindow) -> Bool { windows.contains { $0 === w } }

    /// The window that holds a tab.
    func window(holding id: UUID) -> TerminalWindow? {
        windows.first { $0.store.all.contains { $0.groups.contains { $0.tabs.contains { $0.id == id } } } }
    }

    /// Goes to a tab wherever it is: its window comes forward, then its workspace and the tab. A
    /// tab that has closed since is not found, and nothing happens.
    func goToTab(_ id: UUID) {
        guard let w = window(holding: id) else { return }
        if w !== front { bringForward(w) }
        w.store.goToTab(id)
    }

    /// The tabs with a mark, in every window (each window's status bar shows this).
    var attentionCount: Int { allTabs.filter { $0.attention != Attention.none }.count }

    /// The Dock icon counts the terminals waiting for the user in every window, so a waiting
    /// session shows from anywhere. Not in test runs (they keep away from the system).
    func updateBadge() {
        guard notifier.isEnabled else { return }
        let waiting = allTabs.filter { $0.attention == .notification }.count
        NSApp.dockTile.badgeLabel = waiting > 0 ? "\(waiting)" : nil
    }

    /// A window whose last terminal ended while others stay open: it goes, and leaves the saved
    /// arrangement. Another window is the one in front before this one leaves the list, so nothing
    /// that asks for `front` meanwhile finds the closed one, or none.
    func windowClosed(_ w: TerminalWindow) {
        if front === w {
            front = NSApp.orderedWindows.lazy.compactMap { o in self.windows.first { $0.window === o && $0 !== w } }.first ?? windows.last { $0 !== w }
        }
        windows.removeAll { $0 === w }
        w.tearDown()
        // Gone after this turn of the run loop: the close that ended its last terminal is still on the stack.
        DispatchQueue.main.async { withExtendedLifetime(w) {} }
        rebuildWindowMenu()
        updateBadge()
        refreshStatusBar()
        scheduleSave()
    }

    /// The window a menu command or a shortcut acts on (see `WindowRouting.front`).
    private var routed: TerminalWindow? {
        guard let last = front else { return nil }
        return WindowRouting.front(key: NSApp.keyWindow, main: NSApp.mainWindow, event: NSApp.currentEvent?.window, last: last) { candidate in
            WindowRouting.owner(of: candidate, parent: { $0.sheetParent ?? $0.parent }, ours: { c in self.windows.first { $0.window === c } })
        }
    }
    private func routeToFront() { if let w = routed { front = w } }

    /// The Window menu lists every window after its separator for them, the one in front checked.
    func rebuildWindowMenu() {
        guard let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "Window" }),
              let start = menu.items.firstIndex(where: { $0.identifier == MainMenu.windowList }) else { return }
        menu.items.filter { $0.action == #selector(selectWindow(_:)) }.forEach(menu.removeItem)
        for (i, w) in windows.enumerated() {
            let item = NSMenuItem(title: WindowMenu.title(index: i, workspace: w.store.current.name), action: #selector(selectWindow(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = w === front ? .on : .off
            menu.insertItem(item, at: start + 1 + i)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // First, while every program still runs: the question counts these, and the save at
        // `applicationWillTerminate` writes them.
        captureAISessionsNow()
        // macOS quitting every app for a restart, a shut down or a log out (an update's restart
        // too) gets no question: one would hold the Mac up until someone answered it. The
        // arrangement is saved and the shells end in `applicationWillTerminate`, as at ⌘Q.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let sessionEnds = QuitEvent.isSessionEnd(event)
        // Every quit macOS sends is logged with its reason, so a real restart shows what it sent.
        if event?.eventID == kAEQuitApplication {
            NSLog("[Termspace] quit event, reason %@: %@", QuitEvent.reason(event) ?? "none",
                  sessionEnds ? "the end of the session, quitting without asking" : "not the end of the session")
        }
        let asks = !skipQuitConfirmation && !sessionEnds && runtime?.needsConfirmQuit == true
        if let probe = testQuitProbe { probe(asks); return .terminateCancel }
        guard asks else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit Termspace?"
        alert.informativeText = "Processes are still running in your terminals. Quitting will end them."
            + (AIResume.quitNote(tabs: allTabs.filter { $0.ai != nil }.count).map { " " + $0 } ?? "")
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Keep this order. The arrangement is saved before the shells are ended, and nothing saves
        // after `endAllProcesses`: it finishes every command and shell, and what that leaves
        // behind is not what the user had (each finished command also clears its tab's AI
        // session, which must come back at the next launch). (It blocks without running the run
        // loop, and the process exits right after, so no scheduled save can run either.)
        applySettings()
        let saved = saveLayout()
        statusFolder?.remove()
        TerminalSurfaceView.endAllProcesses()
        // Last of all: a quit killed before it got here still counts as not quitting normally. One
        // whose save failed is told at the next launch: no notice shown now would be seen.
        LaunchMarker.ended(in: supportFolder, saved: saved)
    }

    /// Which tabs run Claude Code or Codex, in every workspace, read off the main thread. A tab
    /// whose session changed is saved with the next save. One look at a time: a call while one
    /// runs waits for it, then makes its own.
    func scanAISessions() async {
        while let running = aiScan { await running.value }
        // Set before the look begins and cleared as its last step, so a caller woken by its end
        // never waits on it again.
        aiScan = Task { @MainActor in
            defer { aiScan = nil }
            aiLooks += 1
            let look = aiLooks, tabs = allTabs.filter { !$0.showsAsRemote }, jobs = tabs.map(\.surface.foregroundProcesses)
            let folders = claudeFolders, home = FileManager.default.homeDirectoryForCurrentUser
            let found = await Task.detached(priority: .utility) { jobs.map { AIResume.find(pids: $0, claudeFolders: folders, home: home) } }.value
            guard look == aiLooks else { return } // a capture at quit or power-off has looked since
            applyAISessions(tabs, jobs, found)
        }
        await aiScan?.value
    }

    /// The same look, at once on the main thread (a few system calls and small reads a tab): at
    /// quit and at power-off, while every program still runs.
    func captureAISessionsNow() {
        aiLooks += 1
        let tabs = allTabs.filter { !$0.showsAsRemote }, jobs = tabs.map(\.surface.foregroundProcesses), home = FileManager.default.homeDirectoryForCurrentUser
        let folders = claudeFolders
        applyAISessions(tabs, jobs, jobs.map { AIResume.find(pids: $0, claudeFolders: folders, home: home) })
    }

    private func applyAISessions(_ tabs: [Tab], _ jobs: [[pid_t]], _ found: [(session: SavedAISession?, pid: pid_t)?]) {
        var changed = false
        // A tab whose job changed since the look (a session that ended meanwhile) waits for the next one.
        for (i, tab) in tabs.enumerated() where !tab.showsAsRemote && tab.surface.foregroundProcesses.first == jobs[i].first {
            // Kept on a miss only when the look saw no session at all, not one it cannot resume.
            let stillRunning = found[i] == nil && tab.aiProcess.map(jobs[i].contains) == true
            let next = AIResume.next(saved: tab.ai, found: found[i]?.session, offered: tab.aiOffered, stillRunning: stillRunning)
            if let f = found[i], f.session != nil { (tab.aiOffered, tab.aiNotTyped, tab.aiProcess) = (false, false, f.pid) } // running again: no longer an offer
            if next != tab.ai { tab.ai = next; changed = true }
        }
        if changed { scheduleSave() }
    }

    /// Saves a second after the last change, so a burst of changes is one write.
    func scheduleSave() {
        guard layoutFile != nil, pendingSave == nil else { return }
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return } // saved directly in the meantime
            self?.saveLayout(waiting: false)
        }
    }

    /// Writes the arrangement on `fileWrites`, unless it is what was last written; `waiting`
    /// returns once every write queued so far is on disk, false when its own failed. A failed
    /// write leaves the file as it was and is reported once, until a write works again; the next
    /// change tries again.
    @discardableResult
    func saveLayout(waiting: Bool = true) -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        defer { if waiting { fileWrites.sync {} } }
        guard let layoutFile, let layout = savedLayout, let data = LayoutFile.encode(layout) else { return true }
        // A write still out may yet fail (its answer has not come back): a save that waits, at quit
        // or power-off, writes these bytes again rather than trust it.
        guard data != lastSavedLayout || (waiting && layoutWritesOut > 0) else { return true }
        // Counted as written from now, so the next change compares with these bytes; a failure
        // forgets them again. A late answer can cost a write, never skip one.
        lastSavedLayout = data
        layoutWritesOut += 1
        // Each answer comes back on the main queue, behind those of the writes queued before it.
        // At quit it never comes (the app has exited), so a save that waits returns its own.
        guard waiting else {
            fileWrites.async {
                let error = LayoutFile.write(data, to: layoutFile)
                DispatchQueue.main.async { MainActor.assumeIsolated { self.layoutWritten(data, error: error) } }
            }
            return true
        }
        let error = fileWrites.sync { LayoutFile.write(data, to: layoutFile) }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.layoutWritten(data, error: error) } }
        return error == nil
    }

    /// The arrangement of every window, as the file keeps it: window 1 in the fields an older build
    /// reads, the others beside them, and which one is in front. nil before the first window.
    var savedLayout: SavedLayout? {
        guard let first = windows.first?.saved else { return nil }
        let others = windows.dropFirst().map(\.saved)
        // One window writes no window fields but its frame (and its default layout for new
        // workspaces, when it has one), so the file stays what it was.
        return SavedLayout(workspaces: first.workspaces, current: first.current, frame: first.frame,
                           otherWindows: others.isEmpty ? nil : others, frontWindow: others.isEmpty ? nil : windows.firstIndex { $0 === front },
                           newWorkspaceLayout: first.newWorkspaceLayout)
    }

    /// The outcome of one `saveLayout` write, on the main thread, in the order they were queued.
    private func layoutWritten(_ data: Data, error: Error?) {
        layoutWritesOut -= 1
        guard let error else { saveFailureShown = false; return }
        if lastSavedLayout == data { lastSavedLayout = nil } // not on disk: the next change writes again
        guard !saveFailureShown, let layoutFile else { return }
        saveFailureShown = true
        let notice = LaunchNotice.saveFailed(error, savedAt: LayoutFile.modified(layoutFile), now: Date())
        announce(Toast(id: UUID(), tabID: Self.saveFailureToastTab, title: notice.title, body: notice.body, lines: 3))
    }

    /// A toast in `window` (nil: the one in front). It lives in the window: when nobody can see the
    /// window (another app is in front, or the window is minimised or covered), macOS shows the
    /// notification too.
    func announce(_ toast: Toast, in window: TerminalWindow? = nil) {
        guard let window = window ?? front else { return }
        window.toasts.show(toast)
        if Self.needsSystemNotification(appActive: NSApp.isActive, windowInSight: WorkspaceController.windowInSight(window.window)) {
            notifier.post(title: toast.title, body: toast.body, tabID: toast.tabID)
        }
    }

    // MARK: Start Here

    /// Workspace › Start Claude Here (`TerminalWindow.startClaudeHere`).
    @objc func startClaudeHere(_ sender: Any?) { front?.startClaudeHere() }
    /// Workspace › Start Codex Here (`TerminalWindow.startCodexHere`).
    @objc func startCodexHere(_ sender: Any?) { front?.startCodexHere() }

    /// Termspace › About Termspace: Settings, on About (version, build, author, copyright).
    @objc func showAbout(_ sender: Any?) {
        showSettings(nil)
        settingsWindow.select(.about)
    }

    // MARK: Settings

    @objc func showSettings(_ sender: Any?) {
        // Test runs keep the main window one level down, behind every other app; Settings stays with it.
        settingsWindow.window.level = window.level
        rereadClaudeFolders()
        settingsWindow.claudeFolders = claudeFolders
        settingsWindow.show()
    }

    /// Claude Code's folders read again, for one that appeared after launch (with its first
    /// session, or a second account's). Never in a test or measurement run.
    func rereadClaudeFolders() {
        guard readsClaudeFolders else { return }
        let folders = ClaudeSessions.configFolders()
        if folders != claudeFolders { claudeFolders = folders }
    }

    /// An edit in the Settings window. The file and the terminals follow in one step a moment
    /// later, so a drag in a colour well is a few reloads and not one per mouse move.
    private func settingsChanged(_ new: AppSettings) {
        settings = new
        guard !settingsApplyScheduled else { return }
        settingsApplyScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            self?.applySettings(waiting: false)
        }
    }

    /// Saves the pending settings and applies them to every open terminal. No shell restarts.
    /// Does nothing when no edit is waiting (also called at quit, and by the self-test to skip the
    /// wait). `waiting` returns once every file write queued so far is on disk.
    func applySettings(waiting: Bool = true) {
        defer { if waiting { fileWrites.sync {} } }
        guard settingsApplyScheduled else { return }
        settingsApplyScheduled = false
        if let settingsFile { settings.save(to: settingsFile) }
        // The new config first: a colour-scheme change makes each terminal ask for a reload,
        // and that must be answered with the new config.
        do {
            runtime.reloadConfig(try GhosttyConfigFile.write(settings, in: supportFolder, themesDirectory: themesDirectory, extra: configExtra))
        } catch {
            NSLog("[Termspace] could not write the terminal config: %@", "\(error)")
        }
        runtime.setColorScheme(dark: settings.isDark)
        for w in windows {
            w.placeInspector(over: settings.inspectorPlacement == .over)
            w.refreshStatusBar() // the usage icons' style and colour
            if w.sidebar.rootView.tools != settings.pinnedCommands { w.workspacesChanged() } // Settings › Claude Tools
        }
        applyChrome()
        applyShortcuts()
        applyTelemetry()
    }

    /// What every new terminal gets: the base variables, and telemetry's while the receiver runs
    /// and nothing sets telemetry up elsewhere.
    var terminalEnvironment: [String: String] {
        baseEnvironment.merging((telemetryConflict == nil ? telemetry : nil).map { TelemetryEnvironment.variables(port: $0.port, token: $0.token) } ?? [:]) { $1 }
    }

    /// Starts the receiver when the setting is on, nothing set up elsewhere and none runs; stops it
    /// only when the setting is off; and gives new terminals the variables to match (none while
    /// telemetry is set up elsewhere: the receiver keeps its port, token and figures for the
    /// terminals it already serves). The same result however often it is called (at launch, after
    /// every settings change, on `recheckTelemetry`): an unrelated edit keeps the port and the token.
    private func applyTelemetry() {
        let on = settings.claudeTelemetry && telemetryAllowed
        telemetryConflict = on ? currentTelemetryConflict() : nil
        if !on {
            if let telemetry { telemetry.stop(); retiredTelemetry.append(telemetry) }
            (telemetry, telemetryUsage) = (nil, [:])
        } else if telemetry == nil, telemetryConflict == nil {
            telemetry = TelemetryReceiver.start { [weak self] receiver, usage in
                // A copy from a receiver switched off since is dropped.
                guard let self, receiver === telemetry else { return }
                telemetryUsage = usage
                refreshInspector()
            }
        }
        allStores.forEach { $0.environment = terminalEnvironment }
        refreshInspector()
    }

    /// Telemetry set up elsewhere, read afresh: this app's environment, then the settings files.
    private func currentTelemetryConflict() -> TelemetryState? { Self.telemetryConflict(root: telemetrySettingsRoot) }
    nonisolated private static func telemetryConflict(root: (home: URL, managed: URL)?) -> TelemetryState? {
        let inherited = ProcessInfo.processInfo.environment
        let docs = root.map { TelemetryEnvironment.settingsDocuments(folders: TelemetryEnvironment.settingsFolders(home: $0.home, inherited: inherited), managed: $0.managed) } ?? []
        return TelemetryEnvironment.conflict(inherited: inherited, settings: docs)
    }

    /// Before every new terminal: telemetry set up elsewhere since the receiver started keeps that
    /// terminal from getting our variables beside another collector's; set up elsewhere no more,
    /// new terminals get them again. (Terminals already open keep theirs.)
    // ponytail: read on the main thread, so a settings folder on a stalled network volume delays a
    // new terminal while the switch is on; the guard must be current, so it is not moved off it.
    private func recheckTelemetry() {
        guard settings.claudeTelemetry && telemetryAllowed, currentTelemetryConflict() != telemetryConflict else { return }
        applyTelemetry()
    }

    /// The session timer's look: the same, read off the main thread (one look at a time), so the
    /// inspector's state follows a change while no terminal is opened.
    private func recheckTelemetryAside() {
        guard settings.claudeTelemetry && telemetryAllowed, !telemetryLooking else { return }
        telemetryLooking = true
        let root = telemetrySettingsRoot
        Task.detached(priority: .utility) { [weak self] in
            let found = Self.telemetryConflict(root: root)
            await MainActor.run {
                guard let self else { return }
                self.telemetryLooking = false
                if found != self.telemetryConflict { self.recheckTelemetry() }
            }
        }
    }

    /// The shortcuts for the settings as they are now: the menu's keys first, then every tooltip
    /// and hint that shows one.
    private func applyShortcuts() {
        let shortcuts = Shortcuts.resolved(settings.shortcuts)
        guard shortcuts != Shortcuts.current else { return }
        Shortcuts.current = shortcuts
        MainMenu.apply(shortcuts)
        for w in windows {
            w.content.shortcutsChanged()
            w.workspacesChanged() // the sidebar is given its hints with each new value
        }
    }

    /// The app's colours for the settings as they are now: the app theme's dark or light side,
    /// or with "Match terminal theme" those of the terminal theme in use.
    private var chromeForSettings: ChromeColors {
        let dark = settings.isDark
        let theme = (dark ? settings.darkTheme : settings.lightTheme).flatMap { TerminalThemes.preview($0, in: themesDirectory) }
        return chromeColors(settings.appTheme, terminal: theme, dark: dark)
    }

    /// Shows the app's colours for the settings as they are now, at once and everywhere. One
    /// pass: set `Palette.current`, let every view that copied a colour copy it again, redraw the
    /// rest, and hand the SwiftUI views a new value (each takes the colours when it is made).
    private func applyChrome() {
        let colors = chromeForSettings
        // The Mac switching appearance under a fixed Light or Dark setting changes nothing here.
        let changed = colors != Palette.current
        Palette.current = colors
        for w in windows {
            w.window.appearance = settings.appearance.nsAppearance
            // The palette's panel is a window of its own: without this its caret and scroller
            // would not match.
            w.palette.panel.appearance = w.window.appearance
            guard changed else { continue }
            w.window.backgroundColor = Palette.window
            w.content.chromeChanged()
            w.palette.applyChrome()
            w.workspacesChanged()
            w.toasts.sync()
            w.refreshInspector()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil) // the one the user was last in
        return true
    }

    /// Minimised, covered, or back in sight (the window's delegate tells it; the self-test calls this).
    func windowDidChangeOcclusionState(_ notification: Notification) { front?.windowDidChangeOcclusionState(notification) }

    /// Back from another app: a branch may have been switched there, so the ones on screen are read again.
    func applicationDidBecomeActive(_ notification: Notification) {
        if sidebar != nil { reloadBranches() } // nil while a failed start shows its alert
    }

    // Every window: a branch, a status, a setting or the time changed for all of them.
    func refreshPaneHeaders() { windows.forEach { $0.refreshPaneHeaders() } }
    func reloadBranches() { windows.forEach { $0.reloadBranches() } }

    static func needsSystemNotification(appActive: Bool, windowInSight: Bool) -> Bool { !appActive || !windowInSight }

    var configDiagnostics: [String] { runtime.diagnostics }

    var inspectedTab: Tab? { front?.inspectedTab }
    func folder(of tab: Tab) -> String? { front?.folder(of: tab) }
    func refreshStatusBar() { windows.forEach { $0.refreshStatusBar() } }
    func openDocument(_ path: String) { front?.openDocument(path) }
    func closeDocument() { front?.closeDocument() }

    /// File > Open File Beside…: starts in the inspected tab's folder.
    @objc func openDocumentPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Open Beside"
        panel.message = "Choose a text or Markdown file to read beside the terminals."
        if let folder = inspectedTab.flatMap(folder(of:)) { panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true) }
        // The answer is for the window the sheet is on, wherever `front` has gone meanwhile (a
        // sheet holds up only its own window). The same in the other sheets below.
        guard let w = front else { return }
        panel.beginSheetModal(for: w.window) { [weak self, weak w] response in
            guard response == .OK, let url = panel.url, let w, self?.isOpen(w) == true else { return }
            w.openDocument(url.path)
        }
    }

    func selectInspectorTab(_ tab: InspectorTab) { front?.selectInspectorTab(tab) }
    func refreshInspector() { windows.forEach { $0.refreshInspector() } }
    func workspacesChanged() { windows.forEach { $0.workspacesChanged() } }

    /// The Workspace menu lists `store`'s workspaces, below its last separator, ⌘1–⌘9.
    func rebuildWorkspaceMenu(_ store: WorkspaceStore) {
        guard let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "Workspace" }) else { return }
        while let last = menu.items.last, last.action == #selector(selectWorkspace(_:)) { menu.removeItem(last) }
        for (i, ws) in store.all.enumerated() {
            let item = NSMenuItem(title: ws.name, action: #selector(selectWorkspace(_:)), keyEquivalent: i < 9 ? "\(i + 1)" : "")
            item.target = self
            item.tag = i
            item.state = ws === store.current ? .on : .off
            menu.addItem(item)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.identifier?.rawValue {
        case "sidebar.toggle": item.title = content.sidebarVisible ? "Hide Sidebar" : "Show Sidebar"
        case "sidebar.move": item.title = content.sidebarOnRight ? "Move Sidebar to the Left" : "Move Sidebar to the Right"
        case "inspector.toggle": item.title = content.inspectorShown ? "Hide Inspector" : "Show Inspector"
        case "pane.zoom": item.state = workspace?.zoomedGroup == nil ? .off : .on
        default: break
        }
        // Remove Task is for a linked worktree only: never a main checkout, a submodule or no repository.
        if item.identifier?.rawValue == "task.remove", GitBranches.shared.repository(routed?.workspace?.workingDirectory) == nil { return false }
        // A window with one workspace would gain nothing from a new one.
        if item.identifier?.rawValue == "workspace.moveToNewWindow", (routed?.store.all.count ?? 0) < 2 { return false }
        // A sheet asks about the terminals behind it. Until it is answered no command changes
        // them. (A switched-off item still takes its key, so the key then does nothing.) Asked of
        // the window the command would act on: a click on a window's sheet leaves `front` as it was.
        let changesTerminals = [#selector(runAction(_:)), #selector(selectWorkspace(_:)), #selector(selectWindow(_:))].contains(item.action)
        return !(changesTerminals && routed?.window.attachedSheet != nil)
    }

    // MARK: Menu actions

    /// Every command in the shortcut table comes through here, from its key, its menu item or
    /// its row in the palette, and goes on to the method the table names.
    @objc func runAction(_ sender: NSMenuItem) {
        guard let action = Shortcuts.action(sender.identifier?.rawValue) else { return }
        routeToFront()
        // A command acts on the terminals, so a palette in front of them closes first and hands
        // the keyboard back. Not for its own command, which closes it anyway, nor for the four
        // Close commands: with the palette in front they close it and nothing else.
        if palette.isOpen, !["palette.toggle", "tab.close", "pane.close", "workspace.close", "window.close"].contains(action.id) { palette.close() }
        NSApp.sendAction(action.selector, to: self, from: sender)
    }

    @objc func newWorkspace(_ sender: Any?) { front?.newWorkspace() }
    /// Workspace › New Workspace with Layout…: asks for the layout even when the window has a default.
    @objc func newWorkspaceWithLayout(_ sender: Any?) { front?.newWorkspace(choose: true) }
    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        panel.message = "Choose a folder for the new workspace. Its terminals start there."
        guard let w = front else { return }
        panel.beginSheetModal(for: w.window) { [weak self, weak w] response in
            guard response == .OK, let url = panel.url, let w, self?.isOpen(w) == true else { return }
            w.newWorkspace(directory: url.path)
        }
    }
    /// Workspace › New Task…: a git worktree on a new branch, beside the repository of the focused
    /// tab's folder (or of a folder the user picks), opened as a workspace (`NewTask`).
    @objc func newTask(_ sender: Any?) {
        guard let w = front, w.window.attachedSheet == nil else { return }
        if let tab = w.workspace.focusedTab, !tab.showsAsRemote, let folder = w.folder(of: tab), GitBranches.shared.known(folder) != nil {
            newTask(at: folder, in: w)
        } else {
            chooseTaskFolder(in: w)
        }
    }

    private func chooseTaskFolder(in w: TerminalWindow) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder in the git repository for the new task."
        panel.beginSheetModal(for: w.window) { [weak self, weak w] response in
            guard response == .OK, let url = panel.url, let w, let self, self.isOpen(w) else { return }
            self.newTask(at: url.path, in: w)
        }
    }

    func newTask(at folder: String, in w: TerminalWindow) {
        Task { [weak self, weak w] in
            let found = await Task.detached(priority: .userInitiated) { NewTask.repository(at: folder) }.value
            guard let self, let w, self.isOpen(w), w.window.attachedSheet == nil else { return }
            switch found {
            case .failure(let failure): self.taskAlert("New Task", failure.message, on: w)
            case .success(let repository):
                let sheet = NewTaskSheet(repository: repository)
                self.newTaskSheet = sheet
                sheet.present(on: w.window) { [weak self, weak w] response in
                    guard let self else { return }
                    self.newTaskSheet = nil
                    guard let w, self.isOpen(w) else { return }
                    switch response {
                    case .alertFirstButtonReturn: self.createTask(sheet.command, task: sheet.name.stringValue, agent: sheet.chosenAgent, in: w)
                    case .alertThirdButtonReturn: self.chooseTaskFolder(in: w) // this sheet has ended: no sheet on a sheet
                    default: if let tab = w.workspace.focusedTab { w.workspace.focus(tab) }
                    }
                }
            }
        }
    }

    /// W1 off the main thread, then the workspace in the new folder (the window's default layout),
    /// with the agent typed at its first prompt, never run.
    private func createTask(_ command: NewTask.Command, task: String, agent: String?, in w: TerminalWindow) {
        announce(Toast(id: UUID(), tabID: UUID(), title: "Creating \(task)…", body: NewTask.display(command), lines: 2), in: w)
        let folder = command.arguments[command.arguments.count - 2]
        Task { [weak self, weak w] in
            let failed = await Task.detached(priority: .userInitiated) { NewTask.create(command) }.value
            // The window may have closed during the checkout: the result goes to the one in front.
            guard let self, let w = w.flatMap({ self.isOpen($0) ? $0 : nil }) ?? self.front else { return }
            if let failed { return self.taskAlert("Couldn't create the task.", failed, on: w) }
            guard let ws = w.store.add(directory: folder, layout: w.store.newWorkspaceLayout ?? .pane), let tab = ws.focusedTab else { return }
            GitBranches.shared.reload(folder)
            switch agent {
            case "claude": ws.typeAtFirstPrompt((NewTask.word(AIResume.claude), false), in: tab)
            case "codex": ws.typeAtFirstPrompt((NewTask.word(AIResume.codex), false), in: tab)
            default: break
            }
        }
    }

    /// Workspace › Remove Task…: looks first (read-only), then asks; git removes only what it
    /// would without --force, and `branch -d` only a merged or pushed branch.
    @objc func removeTask(_ sender: Any?) {
        guard let w = front, w.window.attachedSheet == nil, let ws = w.workspace, let folder = ws.workingDirectory else { return }
        Task { [weak self, weak w, weak ws] in
            let found = await Task.detached(priority: .userInitiated) { NewTask.look(removing: folder) }.value
            guard let self, let w, let ws, self.isOpen(w), w.window.attachedSheet == nil else { return }
            guard case .success(var removal) = found else {
                if case .failure(let failure) = found { self.taskAlert("Remove Task", failure.message, on: w) }
                return
            }
            let tabs = ws.groups.flatMap(\.tabs)
            removal.running = tabs.filter(\.surface.needsConfirmClose).count
            let real = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().path }, folder = real(removal.folder)
            let inside = { (path: String) in let p = real(path); return p == folder || p.hasPrefix(folder + "/") }
            removal.otherTabs = self.allStores.flatMap(\.all).filter { $0 !== ws }.flatMap { other in
                other.groups.flatMap(\.tabs).filter { !$0.showsAsRemote && ($0.directory ?? other.workingDirectory).map(inside) == true }.map { _ in other.name }
            }
            let sheet = RemoveTaskSheet(removal: removal, name: ws.name)
            self.removeTaskSheet = sheet
            sheet.present(on: w.window) { [weak self, weak w, weak ws] response in
                guard let self else { return }
                self.removeTaskSheet = nil
                guard let w, let ws, self.isOpen(w) else { return }
                guard response == .alertFirstButtonReturn else { if let tab = w.workspace.focusedTab { w.workspace.focus(tab) }; return }
                self.performRemoval(sheet.steps, removal: removal, of: ws, in: w)
            }
        }
    }

    /// W2, then W3 (the branch is free once its worktree is gone), then the workspace closes: a
    /// refusal of W2 keeps it, so the user can fix things there. A window's last workspace is
    /// replaced by a fresh one first, so removing a task never closes the window or quits.
    /// Termspace never runs `git branch -D`: it names it.
    private func performRemoval(_ steps: [NewTask.Command], removal: NewTask.Removal, of ws: WorkspaceController, in w: TerminalWindow) {
        Task { [weak self, weak w, weak ws] in
            if let ws, ws.groups.flatMap(\.tabs).contains(where: \.surface.needsConfirmClose) {
                if let self, let w { self.taskAlert("Something is running in this workspace.", "Quit it first, then remove the task.", on: w) }
                return
            }
            let removed = await Task.detached(priority: .userInitiated) { NewTask.perform(steps[0]) }.value
            let refused = removed != nil || steps.count < 2 ? nil : await Task.detached(priority: .userInitiated) { NewTask.perform(steps[1]) }.value
            guard let self, let w = w.flatMap({ self.isOpen($0) ? $0 : nil }) ?? self.front else { return }
            if let removed {
                return self.taskAlert("Couldn't remove the task.", (NewTask.sentences(removal).filter { !$0.hasPrefix("Nothing is lost") } + ["git refused; its words are below.", removed]).joined(separator: "\n\n"), on: w)
            }
            if let ws, let owner = self.windows.first(where: { $0.store.all.contains { $0 === ws } }) {
                if owner.store.all.count == 1 { owner.store.add() }
                owner.store.close(ws, force: true)
            }
            let name = (removal.folder as NSString).lastPathComponent
            if let refused, let branch = removal.branch {
                let force = "git branch -D -- \(NewTask.word(branch))"
                self.taskAlert("The folder is removed. The branch \(branch) stays.",
                               "git branch -d refused (below). To delete it anyway, run `\(force)` in \((removal.main as NSString).abbreviatingWithTildeInPath) yourself.\n\n\(refused)",
                               on: w, copy: force)
            } else {
                self.announce(Toast(id: UUID(), tabID: UUID(), title: "Removed \(name)", body: steps.count > 1 ? "Its folder and its branch." : "Its folder is removed.", lines: 2), in: w)
            }
        }
    }

    /// The last alert New Task or Remove Task showed (the self-test reads it).
    private(set) var lastTaskAlert: (title: String, text: String)?
    func lastTaskAlertClear() { lastTaskAlert = nil }

    private func taskAlert(_ title: String, _ text: String, on w: TerminalWindow, copy: String? = nil) {
        lastTaskAlert = (title, text)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        if copy != nil { alert.addButton(withTitle: "Copy Command") }
        if w.workspace?.headless == true { return } // the self-test reads lastTaskAlert
        // Another sheet on the window (Settings' panel, a close question) is answered first: this waits for it.
        Task { [weak self, weak w] in
            while let w, w.window.attachedSheet != nil { try? await Task.sleep(for: .milliseconds(300)) }
            guard let self, let target = w.flatMap({ self.isOpen($0) ? $0 : nil }) ?? self.front else { return }
            alert.beginSheetModal(for: target.window) { response in
                if response == .alertSecondButtonReturn, let copy {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copy, forType: .string)
                }
            }
        }
    }

    @objc func closeWorkspace(_ sender: Any?) { if !closeWhatIsInFront() { store.close(store.current) } }
    @objc func selectWorkspace(_ sender: NSMenuItem) {
        routeToFront()
        store.select(index: sender.tag)
    }
    @objc func toggleSidebar(_ sender: Any?) { content.sidebarVisible.toggle() }
    @objc func moveSidebar(_ sender: Any?) { front?.moveSidebar(sender) }
    @objc func toggleInspector(_ sender: Any?) { front?.toggleInspector(sender) }
    @objc func toggleCommandPalette(_ sender: Any?) { palette.toggle() }

    /// What the palette lists: workspaces (the front window's first, with ⌘1…⌘9, then the other
    /// windows'), every window's terminals, then every command in the menu bar, so a new menu
    /// item is in the palette without being listed a second time.
    func paletteCommands() -> [PaletteCommand] {
        var out: [PaletteCommand] = []
        let ordered = windows.filter { $0 === front } + windows.filter { $0 !== front }
        for w in ordered {
            let number = (windows.firstIndex { $0 === w } ?? 0) + 1
            for (i, ws) in w.store.all.enumerated() {
                let folder = ((ws.workingDirectory ?? "~") as NSString).abbreviatingWithTildeInPath
                out.append(PaletteCommand(id: "workspace-\(ws.id)", title: ws.name, subtitle: w === front ? folder : "Window \(number) · \(folder)",
                                          symbol: "folder", shortcut: w === front ? Shortcut("cmd+\(i + 1)")?.display : nil, keywords: ["workspace"],
                                          run: { [weak self, weak w, weak ws] in
                                              guard let self, let w, let ws else { return }
                                              if w !== self.front { self.bringForward(w) }
                                              w.store.select(ws)
                                          }))
            }
        }
        for ws in ordered.flatMap(\.store.all) {
            for tab in ws.groups.flatMap(\.tabs) {
                let id = tab.id
                out.append(PaletteCommand(id: "terminal-\(id)", title: tab.displayTitle, subtitle: ws.name,
                                          symbol: tab.showsAsRemote ? "network" : "terminal", shortcut: nil, keywords: ["terminal", "tab"],
                                          run: { [weak self] in self?.goToTab(id) }))
            }
        }
        var listed = Set<String>() // a command in two menus (Move Workspace to New Window) is one row
        for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] where menu.title != "Edit" {
            menu.update() // runs validateMenuItem, so titles like "Hide Sidebar" are current
            // Not the hidden second item for ⌘= (it is Bigger Text again), nor the palette itself.
            for item in menu.items where item.isEnabled && !item.isHidden && item.action != nil
                && item.identifier?.rawValue != "palette.toggle" && item.action != #selector(selectWorkspace(_:)) && item.action != #selector(selectWindow(_:))
                && (Shortcuts.action(item.identifier?.rawValue) == nil || listed.insert(item.identifier!.rawValue).inserted) {
                // macOS may move a fixed item to a key of its own (Globe+F for Enter Full Screen,
                // keeping ⌃⌘F on a hidden item): the row then shows the key from the table.
                let shortcut = Shortcut(item: item).flatMap { $0.hasCommandOrControl ? $0 : nil } ?? Shortcuts.fixedShortcut(item.title)
                out.append(PaletteCommand(id: "menu-\(menu.title)-\(item.title)", title: item.title, subtitle: menu.title, symbol: "command",
                                          shortcut: shortcut?.display, keywords: [],
                                          run: { [weak item] in
                                              if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
                                          }))
            }
        }
        return out
    }
    @objc func newTab(_ sender: Any?) { workspace.addTab() }

    /// Copies the Claude Code plugin out of the app and shows how to switch it on. Claude Code's
    /// own commands, run by the user, change ~/.claude; the app never does.
    @objc func installClaudeCodeIntegration(_ sender: Any?) {
        guard let w = front, w.window.attachedSheet == nil else { return }
        do {
            let plugin = try ClaudeCodeIntegration.install(from: Bundle.main.resourceURL!.appendingPathComponent("claude-code"), to: supportFolder)
            let sheet = ClaudeCodeSheet(plugin: plugin)
            claudeCodeSheet = sheet
            sheet.present(on: w.window) { [weak self, weak w] in
                guard let self else { return }
                self.claudeCodeSheet = nil
                if let w, self.isOpen(w), let tab = w.workspace.focusedTab { w.workspace.focus(tab) }
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't copy the Claude Code plugin"
            alert.informativeText = "\(error.localizedDescription)"
            alert.beginSheetModal(for: w.window)
        }
    }

    /// Asks for a host and opens a remote tab. The list offers the aliases in `~/.ssh/config`.
    @objc func newRemoteConnection(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Connect to a server"
        alert.informativeText = "Opens a tab and runs ssh in it. Type a host (user@host) or pick one from your ~/.ssh/config. "
            + "Passwords and keys stay with ssh; Termspace remembers only the host name."
        let box = NSComboBox(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        box.addItems(withObjectValues: SSH.configuredHosts)
        box.placeholderString = "user@host"
        box.completes = true
        alert.accessoryView = box
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = box
        guard let w = front else { return }
        alert.beginSheetModal(for: w.window) { [weak self, weak w] response in
            guard response == .alertFirstButtonReturn, let w, self?.isOpen(w) == true else { return }
            let host = box.stringValue.trimmingCharacters(in: .whitespaces)
            guard SSH.isValid(host) else {
                let why = NSAlert()
                why.messageText = "“\(host)” is not a host name Termspace can use"
                why.informativeText = "Use a host, user@host, or an alias from ~/.ssh/config. Ports, keys and other options go in ~/.ssh/config."
                why.beginSheetModal(for: w.window)
                return
            }
            w.workspace.addSSHTab(host)
        }
    }
    @objc func splitRight(_ sender: Any?) { workspace.split(vertical: true) }
    @objc func splitDown(_ sender: Any?) { workspace.split(vertical: false) }
    @objc func closeTab(_ sender: Any?) {
        if closeWhatIsInFront() { return }
        if let t = workspace.focusedTab { workspace.close(t) }
    }
    @objc func closePane(_ sender: Any?) { if !closeWhatIsInFront() { workspace.closeFocusedGroup() } }
    @objc func renameTab(_ sender: Any?) {
        if let tab = workspace.focusedTab, let group = workspace.group(of: tab) { workspace.view(for: group)?.beginRename(tab) }
    }
    /// Empties the screen and the scrollback of the terminal that has the keyboard.
    @objc func clearTerminal(_ sender: Any?) { workspace.focusedTab?.surface.perform("clear_screen") }
    @objc func nextWorkspace(_ sender: Any?) { store.selectAdjacent(1) }
    @objc func previousWorkspace(_ sender: Any?) { store.selectAdjacent(-1) }
    @objc func nextPane(_ sender: Any?) { workspace.focusAdjacentGroup(1) }
    @objc func previousPane(_ sender: Any?) { workspace.focusAdjacentGroup(-1) }
    @objc func biggerText(_ sender: Any?) { setFontSize(settings.fontSize + 1) }
    @objc func smallerText(_ sender: Any?) { setFontSize(settings.fontSize - 1) }
    @objc func actualTextSize(_ sender: Any?) { setFontSize(AppSettings().fontSize) }

    /// Through the Settings window's own path: the change is saved and reaches every terminal
    /// like any other setting, and an open Settings window shows the new size.
    private func setFontSize(_ size: Double) {
        let sizes = AppSettings.fontSizes
        settingsWindow.apply { $0.fontSize = min(max(size, sizes.lowerBound), sizes.upperBound) }
    }

    /// The Close commands with the palette, Settings or its colour panel in front close that,
    /// never a terminal or a workspace behind it. Returns whether it closed something.
    private func closeWhatIsInFront() -> Bool {
        if palette.isOpen { palette.close(); return true }
        if let key = NSApp.keyWindow, key.delegate is SettingsWindowController || key is NSColorPanel { key.performClose(nil); return true }
        return false
    }
    @objc func nextTab(_ sender: Any?) { workspace.selectAdjacentTab(1) }
    @objc func previousTab(_ sender: Any?) { workspace.selectAdjacentTab(-1) }
    @objc func focusLeft(_ sender: Any?) { workspace.moveFocus(.left) }
    @objc func focusRight(_ sender: Any?) { workspace.moveFocus(.right) }
    @objc func focusUp(_ sender: Any?) { workspace.moveFocus(.up) }
    @objc func focusDown(_ sender: Any?) { workspace.moveFocus(.down) }
    @objc func zoomPane(_ sender: Any?) { workspace.toggleZoom() }
    @objc func moveTabToNextGroup(_ sender: Any?) { workspace.moveFocusedTab(toNext: true) }
    @objc func moveTabToPreviousGroup(_ sender: Any?) { workspace.moveFocusedTab(toNext: false) }

    private func fatal(_ message: String) -> Never {
        // Test/measurement runs: leave a failed report instead of a modal nobody can answer.
        if let dir = SelfTest.requestedDir ?? Perf.requestedDir {
            let report: [String: Any] = ["complete": false, "passed": false, "error": message]
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? JSONSerialization.data(withJSONObject: report).write(to: dir.appendingPathComponent(SelfTest.requestedDir != nil ? "report.json" : "perf.json"))
            exit(2)
        }
        let alert = NSAlert()
        alert.messageText = "Termspace can't start"
        alert.informativeText = message
        alert.runModal()
        // Said here: the next launch reports only what this one found and never showed.
        LaunchMarker.putBack(lastRun, in: supportFolder)
        exit(1)
    }
}

/// Window content: a title-bar band on top (traffic lights sit on it), a status bar along the
/// bottom, and between them the sidebar, a flush column, beside the pane area, whose panes float
/// as cards. Laid out by hand so the pane area is never re-parented: its terminals must not
/// leave the window when the sidebar hides, moves or resizes.
@MainActor
final class WindowContentView: NSView, ChromeColored {
    let paneArea: NSView
    let sidebar: NSView
    /// On the other side from the sidebar.
    let inspector: NSView
    /// The toasts. They lie over the pane area and let every click beside a toast through.
    let toasts: NSView
    let titleBar = TitleBarView()
    /// The strip along the window's bottom edge, under the sidebar and the panes.
    let statusBar = StatusBarView()
    /// The line on the sidebar's inner edge.
    private let sidebarEdge = HairlineView()
    private let inspectorEdge = HairlineView()
    /// The width the inspector asks for, as the window has room: what it shows, at the design's
    /// width or the one it was dragged to (see `InspectorWidth`, set by the app).
    var inspectorWidth: CGFloat = CGFloat(InspectorTab.session.width) { didSet { if inspectorWidth != oldValue { needsLayout = true } } }
    /// Where a drag of the inspector's edge stops on the narrow side (`InspectorWidth.dragFloor`).
    var inspectorDragFloor = CGFloat(InspectorWidth.narrowest)
    /// The inspector's edge was dragged to a width, or double-clicked (nil: back to the design's).
    /// The view does not know what the inspector shows; the app keeps the width for that.
    var onInspectorResize: ((Double?) -> Void)?
    /// Narrower than this, the inspector steps aside (as if hidden) until the window grows again.
    static let inspectorMinWidth: CGFloat = 240
    /// On screen: asked for and with room for it (as of the last layout). One sliding out is
    /// still drawn but no longer shown.
    var inspectorShown: Bool { !inspector.isHidden && inspectorVisible }
    /// Over the terminals (Settings › Appearance › Inspector) instead of beside them: the panes
    /// keep their width and the inspector covers their edge, sliding in from the window's edge.
    var inspectorOver = false { didSet { if inspectorOver != oldValue { placementChanged() } } }
    /// How far the inspector over the terminals is in: 0 out of sight, 1 all the way. `layout()`
    /// places it from this, so a resize mid-slide keeps it at the edge. Beside, it is always 1.
    private(set) var inspectorSlide: CGFloat = 1
    private var slideTimer: Timer?
    /// A click in the terminals, or Esc in the inspector, while it is over them: the app closes it
    /// (and gives the keyboard back to the terminal).
    var onDismissInspector: ((_ animated: Bool) -> Void)?
    private var clickMonitor: Any?
    static let slideDuration: CFTimeInterval = 0.2
    static let titleBarHeight = TitleBarView.height
    static let statusBarHeight: CGFloat = 36 // UI-Layout-Spec.json bottomBarHeight
    static let gap: CGFloat = 8
    static let sidebarWidths: ClosedRange<CGFloat> = 140...420
    /// The terminals keep at least this much width; in a narrow window the sidebar gives way first.
    static let minPaneWidth: CGFloat = 240

    // A drag of the sidebar's edge ends when the sidebar is hidden or changes sides, whoever does
    // it (its button, Move Sidebar, the inspector making room): the rest of the drag would size a
    // sidebar nobody sees, or measure from the other side. The width it reached is kept.
    var sidebarVisible = true { didSet { if !sidebarVisible { endSidebarDrag() }; sidebarChanged() } }
    // Set directly it is at once; `setInspector(visible:animated:)` slides it.
    var inspectorVisible = true { didSet { if !sliding { stopSlide(at: inspectorVisible ? 1 : 0) }; sidebarChanged() } }
    private var sliding = false
    var sidebarOnRight = false { didSet { if sidebarOnRight != oldValue { endSidebarDrag() }; sidebarChanged() } }
    var sidebarWidth: CGFloat = 224 { // UI-Layout-Spec.json sidebar.defaultWidth
        didSet {
            // Swift does not call an observer again for a set inside it, so this clamps in place.
            sidebarWidth = min(max(sidebarWidth, Self.sidebarWidths.lowerBound), Self.sidebarWidths.upperBound)
            sidebarChanged()
        }
    }
    /// The sidebar was shown, hidden, moved or resized (so the app can remember it).
    var onSidebarChange: (() -> Void)?
    private enum Drag { case sidebar, inspector }
    private var drag: Drag?
    private var dragStartWidth: CGFloat = 0
    /// The most the inspector can have: the width left after the sidebar, less the terminals'
    /// minimum (as of the last layout).
    private var inspectorRoom: CGFloat = 0

    init(paneArea: NSView, sidebar: NSView, inspector: NSView, toasts: NSView) {
        self.paneArea = paneArea
        self.sidebar = sidebar
        self.inspector = inspector
        self.toasts = toasts
        super.init(frame: .zero)
        wantsLayer = true
        applyChrome()
        addSubview(titleBar)
        addSubview(statusBar)
        addSubview(sidebar)
        addSubview(sidebarEdge)
        addSubview(paneArea)
        addSubview(inspector) // in front of the panes: over them, it covers their edge
        addSubview(inspectorEdge)
        addSubview(toasts) // after the pane area and the inspector = in front of them
    }
    required init?(coder: NSCoder) { fatalError() }

    func applyChrome() { layer?.backgroundColor = Palette.window.cgColor }

    /// Drawn: asked for, or over the terminals and still sliding out.
    private var inspectorDrawn: Bool { inspectorVisible || inspectorOver && inspectorSlide > 0 }

    private func sidebarChanged() {
        sidebar.isHidden = !sidebarVisible
        sidebarEdge.isHidden = !sidebarVisible
        inspector.isHidden = !inspectorDrawn
        inspectorEdge.isHidden = !inspectorVisible || inspectorOver
        watchClicks()
        // Straight into the bar, not through onSidebarChange: that one is unset in test runs.
        titleBar.state.sidebarVisible = sidebarVisible
        titleBar.state.sidebarOnRight = sidebarOnRight
        needsLayout = true
        onSidebarChange?()
    }

    /// The gap between the sidebar and the pane area; dragging it resizes the sidebar.
    var sidebarHandle: NSRect {
        guard sidebarVisible else { return .zero }
        let f = sidebar.frame
        return NSRect(x: sidebarOnRight ? f.minX - Self.gap : f.maxX, y: f.minY, width: Self.gap, height: f.height)
    }

    /// The gap on the inspector's inner edge; dragging it resizes the inspector. None while it is
    /// hidden or stepped aside.
    var inspectorHandle: NSRect {
        guard inspectorShown else { return .zero }
        let f = inspector.frame
        return NSRect(x: sidebarOnRight ? f.maxX : f.minX - Self.gap, y: f.minY, width: Self.gap, height: f.height)
    }

    override func layout() {
        super.layout()
        let h = Self.titleBarHeight, s = Self.statusBarHeight, g = Self.gap
        titleBar.frame = NSRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
        statusBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: s)
        // Between the two bars: the sidebar touches them and the window's edge; the panes keep
        // a gap to everything.
        let middle = NSRect(x: 0, y: s, width: bounds.width, height: bounds.height - h - s)
        var panes = middle.insetBy(dx: g, dy: g)
        if sidebarVisible {
            let w = max(0, min(sidebarWidth, panes.width - Self.minPaneWidth))
            sidebar.frame = NSRect(x: sidebarOnRight ? middle.maxX - w : 0, y: middle.minY, width: w, height: middle.height)
            sidebarEdge.frame = NSRect(x: sidebarOnRight ? sidebar.frame.minX - 1 : w, y: middle.minY, width: 1, height: middle.height)
            panes.size.width -= w
            if !sidebarOnRight { panes.origin.x += w }
        }
        if inspectorOver {
            // Over the terminals: they keep their width; the inspector covers the room beside the
            // sidebar up to two handles' widths, as far in as it has slid (with Reduce Motion it fades).
            let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let free = panes.insetBy(dx: -g, dy: -g)
            inspectorRoom = free.width - 2 * g
            let frame = InspectorOverlay.frame(free: free, asked: inspectorWidth, onLeft: sidebarOnRight, slide: still ? 1 : inspectorSlide, minWidth: Self.inspectorMinWidth, gap: g)
            inspector.isHidden = !inspectorDrawn || frame == nil
            inspector.alphaValue = still ? inspectorSlide : 1
            inspectorEdge.isHidden = true
            titleBar.state.inspectorVisible = inspectorShown
            if let frame { inspector.frame = frame }
            paneArea.frame = panes
            toasts.frame = panes
            window?.invalidateCursorRects(for: self)
            return
        }
        inspectorRoom = panes.width - Self.minPaneWidth
        let inspectorDrawn = min(inspectorWidth, inspectorRoom)
        inspector.isHidden = !inspectorVisible || inspectorDrawn < Self.inspectorMinWidth
        inspectorEdge.isHidden = inspector.isHidden
        // The title bar's button says what is on screen, not what was asked for.
        titleBar.state.inspectorVisible = inspectorShown
        if !inspector.isHidden {
            let w = inspectorDrawn
            let left = sidebarOnRight
            inspector.frame = NSRect(x: left ? 0 : middle.maxX - w, y: middle.minY, width: w, height: middle.height)
            inspectorEdge.frame = NSRect(x: left ? w : inspector.frame.minX - 1, y: middle.minY, width: 1, height: middle.height)
            panes.size.width -= w
            if left { panes.origin.x += w }
        }
        paneArea.frame = panes
        toasts.frame = panes
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        if sidebarVisible { addCursorRect(sidebarHandle, cursor: .resizeLeftRight) }
        if inspectorShown { addCursorRect(inspectorHandle, cursor: .resizeLeftRight) }
    }

    /// Over the terminals, the inspector's handle lies on a terminal's edge: it is the handle there.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // A toast in front keeps its clicks.
        if inspectorOver, inspectorHandle.contains(convert(point, from: superview)), toasts.hitTest(convert(point, from: superview)) == nil { return self }
        return super.hitTest(point)
    }

    /// Shows or hides the inspector. Over the terminals, `animated` slides it (a pointer did it;
    /// a key does it at once), from wherever a slide still going has got to.
    func setInspector(visible: Bool, animated: Bool) {
        guard inspectorOver, animated, window != nil else { inspectorVisible = visible; return }
        sliding = true
        inspectorVisible = visible
        sliding = false
        slideTimer?.invalidate()
        let start = CACurrentMediaTime(), from = inspectorSlide, to: CGFloat = visible ? 1 : 0
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard self != nil else { return timer.invalidate() }
            MainActor.assumeIsolated { self?.slideStep(start: start, from: from, to: to) }
        }
        slideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func slideStep(start: CFTimeInterval, from: CGFloat, to: CGFloat) {
        let t = min((CACurrentMediaTime() - start) / Self.slideDuration, 1)
        inspectorSlide = from + (to - from) * InspectorOverlay.drawer(t)
        if t >= 1 { stopSlide(at: to) } else { needsLayout = true }
    }

    /// Ends a slide where it is going: an inspector that slid out stops being drawn.
    private func stopSlide(at slide: CGFloat) {
        slideTimer?.invalidate()
        slideTimer = nil
        inspectorSlide = inspectorOver ? slide : 1
        inspector.isHidden = !inspectorDrawn
        needsLayout = true
    }

    /// A click in the terminals (outside the inspector): it closes the inspector over them.
    func terminalClicked() {
        if inspectorOver && inspectorShown { onDismissInspector?(true) }
    }

    /// A window that closes with the inspector open over the terminals leaves no monitor or timer behind.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil else { return }
        slideTimer?.invalidate()
        slideTimer = nil
        if let monitor = clickMonitor { NSEvent.removeMonitor(monitor) }
        clickMonitor = nil
    }

    private func placementChanged() {
        stopSlide(at: inspectorVisible ? 1 : 0)
        inspector.alphaValue = 1
        inspector.shadow = inspectorOver ? {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 16
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            return shadow
        }() : nil
        sidebarChanged()
    }

    /// While the inspector is over the terminals, a click in them closes it; the click still goes
    /// to the terminal. A click on the inspector, its handle or the bars does not.
    private func watchClicks() {
        let watching = inspectorOver && inspectorVisible
        if watching, clickMonitor == nil {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                if let self, event.window === self.window {
                    let p = self.convert(event.locationInWindow, from: nil)
                    // A toast in front of the terminals keeps its clicks (its tab, its ×).
                    if self.paneArea.frame.contains(p), !self.inspector.frame.contains(p), !self.inspectorHandle.contains(p), self.toasts.hitTest(p) == nil { self.terminalClicked() }
                }
                return event
            }
        } else if !watching, let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
    }

    /// Like a split-view divider, the handles work on the first click in a window that is not key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        event.map { e in [sidebarHandle, inspectorHandle].contains { $0.contains(convert(e.locationInWindow, from: nil)) } } ?? false
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        drag = sidebarHandle.contains(p) ? .sidebar : inspectorHandle.contains(p) ? .inspector : nil
        guard let drag else { return super.mouseDown(with: event) }
        if drag == .inspector {
            // A double-click gives back the design's width, and that is all it does: the pointer
            // still sits on the old edge, so a drag from it would put the old width back.
            if event.clickCount == 2 { self.drag = nil; onInspectorResize?(nil); return }
            // The width asked for, not the one drawn (in a squeezed window they differ): a drag
            // that moves nothing on screen goes back to it.
            dragStartWidth = inspectorWidth
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return super.mouseDragged(with: event) }
        // The pointer stays on the middle of the handle, half a gap beyond the column's edge.
        let x = convert(event.locationInWindow, from: nil).x, edge = Self.gap / 2
        switch drag {
        case .sidebar: sidebarWidth = sidebarOnRight ? bounds.width - x - edge : x - edge
        case .inspector:
            inspectorWidth = CGFloat(InspectorWidth.dragged(x: Double(x), boundsWidth: Double(bounds.width), onLeft: sidebarOnRight, gap: Double(Self.gap),
                                                            room: Double(inspectorRoom), floor: Double(inspectorDragFloor)))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return super.mouseUp(with: event) }
        self.drag = nil
        guard drag == .inspector else { return }
        // Only a width that moved the column is remembered: the app keeps it for what the
        // inspector shows. Otherwise the column asks for what it asked before the drag.
        if let w = InspectorWidth.kept(Double(inspectorWidth), from: Double(dragStartWidth), room: Double(inspectorRoom)) {
            onInspectorResize?(w)
        } else {
            inspectorWidth = dragStartWidth
        }
    }

    /// What the inspector shows changed, or it was hidden or moved to the other side, under a drag
    /// of its edge: the drag stops there and keeps nothing (the app sets the new width).
    func endInspectorDrag() {
        if drag == .inspector { drag = nil }
    }

    /// See `sidebarVisible`: called when the sidebar is hidden or changes sides.
    private func endSidebarDrag() {
        if drag == .sidebar { drag = nil }
    }
}

/// A line in the hairline colour. Clicks go through it: it lies on a resize handle.
final class HairlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        Palette.hairline.setFill()
        bounds.fill()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Our generated Ghostty config. The user's Ghostty config is never read, so their Ghostty
/// keybinds and themes can't leak in; every Ghostty shortcut is cleared and the app owns them.
/// The text itself comes from the settings (`AppSettings.ghosttyConfig`).
enum GhosttyConfigFile {
    /// Writes the two built-in theme files (the app theme's own terminal colours) and the config
    /// for `settings` into `support` (the app's own folder, or a test run's). Returns the config's URL.
    static func write(_ settings: AppSettings, in support: URL, themesDirectory: URL, extra: String = "") throws -> URL {
        let dir = support.appendingPathComponent("ghostty")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in AppSettings.builtinThemeFiles(for: settings.builtinTheme) {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let url = dir.appendingPathComponent("termspace.conf")
        try settings.ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: dir, extra: extra)
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

enum MainMenu {
    /// The separator after which the Window menu lists the windows.
    static let windowList = NSUserInterfaceItemIdentifier("window.list")
    /// The menu bar: the commands of the shortcut table (`Shortcuts.actions`), whose keys the
    /// user can change, and the macOS items whose keys are fixed (`Shortcuts.fixed`).
    @MainActor
    static func build(target: AppDelegate) -> NSMenu {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            item.submenu = m
            main.addItem(item)
        }
        /// An item with the fixed key that goes with its title, if there is one. A nil target
        /// sends the action to whatever has the keyboard, then to its window.
        func fixed(_ title: String, _ action: Selector, target t: AnyObject? = nil) -> NSMenuItem {
            let shortcut = Shortcuts.fixedShortcut(title)
            let i = NSMenuItem(title: title, action: action, keyEquivalent: shortcut?.menuKey ?? "")
            i.keyEquivalentModifierMask = shortcut?.mods ?? []
            i.target = t
            return i
        }
        func find(_ title: String, _ action: NSTextFinder.Action) -> NSMenuItem {
            let item = fixed(title, #selector(NSResponder.performTextFinderAction(_:)))
            item.tag = action.rawValue
            return item
        }
        /// The table's commands for one menu. Their keys are set by `apply`, below.
        func commands(_ menu: String) -> [NSMenuItem] {
            var items: [NSMenuItem] = []
            func add(_ action: AppAction, hidden: Bool = false) {
                let item = NSMenuItem(title: action.title, action: #selector(AppDelegate.runAction(_:)), keyEquivalent: "")
                item.target = target
                item.identifier = NSUserInterfaceItemIdentifier(action.id)
                item.isHidden = hidden
                item.allowsKeyEquivalentWhenHidden = hidden
                items.append(item)
            }
            for action in Shortcuts.actions where action.menu == menu {
                if action.startsGroup { items.append(.separator()) }
                add(action)
            }
            // A second, hidden item for Bigger Text: ⌘= without Shift (see `Shortcuts.biggerTwin`).
            // Last in its menu, and so last of all commands: of two items on one key the first
            // wins, and macOS may move this one to another key (see `apply`).
            if let bigger = Shortcuts.action("font.bigger"), bigger.menu == menu { add(bigger, hidden: true) }
            // Moving a workspace is about windows too: listed again under Close Window.
            if menu == "Window", let move = Shortcuts.action("workspace.moveToNewWindow") { add(move) }
            return items
        }

        menu("Termspace", [
            fixed("About Termspace", #selector(AppDelegate.showAbout(_:)), target: target),
            .separator(),
            fixed("Settings…", #selector(AppDelegate.showSettings(_:)), target: target),
            .separator(),
            fixed("Hide Termspace", #selector(NSApplication.hide(_:)), target: NSApp),
            fixed("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), target: NSApp),
            fixed("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
            .separator(),
            fixed("Quit Termspace", #selector(NSApplication.terminate(_:))),
        ])
        menu("Shell", commands("Shell"))
        // The open workspaces are listed below the last separator (AppDelegate.rebuildWorkspaceMenu), ⌘1–⌘9.
        menu("Workspace", commands("Workspace") + [.separator()])
        // These go to whatever has the keyboard: a terminal, or a text field of the app's own
        // (a tab's name, the palette's search), which is where Undo, Redo and Cut matter.
        menu("Edit", [
            fixed("Undo", Selector(("undo:"))),
            fixed("Redo", Selector(("redo:"))),
            .separator(),
            fixed("Cut", #selector(NSText.cut(_:))),
            fixed("Copy", #selector(NSText.copy(_:))),
            fixed("Paste", #selector(NSText.paste(_:))),
            fixed("Select All", #selector(NSText.selectAll(_:))),
            .separator(),
            // Find in a file open beside the terminals (its text view's find bar); off elsewhere.
            find("Find…", .showFindInterface),
            find("Find Next", .nextMatch),
            find("Find Previous", .previousMatch),
        ])
        menu("View", commands("View"))
        // To the window in front, so AppKit switches them off where they don't apply (Settings
        // can't be minimised) and renames the last one while the window is full screen.
        // Not made the app's windows menu: the list of windows AppKit would add there would also
        // turn up in the command palette. The list of windows after the last separator is the
        // app's own (AppDelegate.rebuildWindowMenu), kept out of the palette.
        let windowList = NSMenuItem.separator()
        windowList.identifier = MainMenu.windowList
        menu("Window", [
            fixed("Minimize", #selector(NSWindow.performMiniaturize(_:))),
            fixed("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            fixed("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:))),
        ] + commands("Window") + [windowList])
        apply(Shortcuts.current, to: main)
        return main
    }

    /// Gives every command's menu item its key. An item changed in place has its new key at once.
    @MainActor
    static func apply(_ shortcuts: [String: Shortcut], to main: NSMenu? = NSApp.mainMenu) {
        for item in main?.items.compactMap(\.submenu).flatMap(\.items) ?? [] {
            guard let action = Shortcuts.action(item.identifier?.rawValue) else { continue }
            let shortcut = item.isHidden ? Shortcuts.biggerTwin(shortcuts) : shortcuts[action.id]
            // macOS moves a key that the keyboard can't reach the way a US one does to one it
            // can (measured on a Japanese keyboard: ⌘= becomes ⌘;). Right for a default, wrong
            // for a key the user pressed: that one must stay exactly what was recorded.
            // ponytail: where macOS moves a default (a German keyboard has no plain ]), the menu
            // bar and the palette show the moved key and Settings still shows the default. Read
            // the key back from the menu item for Settings if that confuses anyone.
            item.allowsAutomaticKeyEquivalentLocalization = item.isHidden || shortcut == action.shortcut
            item.keyEquivalent = shortcut?.menuKey ?? ""
            item.keyEquivalentModifierMask = shortcut?.mods ?? []
        }
    }
}
