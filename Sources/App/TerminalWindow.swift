import AppKit
import TerminalAdapter

/// One terminal window: its views, its workspaces, its inspector and the open file. The app
/// (AppDelegate) keeps what is app-wide: the terminal engine, settings, saving, the AI sessions'
/// look, the timer, the menus, the list of windows and quitting. It is its window's delegate.
@MainActor
final class TerminalWindow: NSObject, NSWindowDelegate {
    unowned let app: AppDelegate
    private(set) var window: NSWindow!
    private(set) var store: WorkspaceStore!
    /// The workspace on screen.
    var workspace: WorkspaceController! { store?.current }
    private(set) var content: WindowContentView!
    private(set) var sidebar: SidebarHost!
    /// The column on the other side: the session in the inspected tab (Inspector.swift).
    private(set) var inspector: InspectorHost!
    private(set) var inspectorTab = InspectorTab.session
    /// Not a test or measurement run: the sidebar and the inspector are remembered.
    private var savesLayout = false
    /// The usage icons the inspected tab last reported, kept while a tab without any is in view.
    private var lastGauges: [UsageGauge] = []
    /// Folded sections and opened details (see `InspectorState.flags`); the folded ones are remembered.
    private var inspectorFlags: Set<String> = []
    private var toolsQuery = ""
    private var inspectorJump: InspectorState.Jump?
    /// Only goes up: two jumps to the same section are two requests (the second scrolls again).
    private var jumpSerial = 0
    private var gitExpanded = false
    /// The widths the inspector was dragged to, by `InspectorWidthMode` (unset = the design's).
    private(set) var inspectorWidths: [String: Double] = [:]
    private var inspectorWidthMode: InspectorWidthMode { InspectorWidth.mode(tab: inspectorTab, gitExpanded: gitExpanded, document: document != nil) }
    /// The tab the inspector and the status bar stay on while the keyboard moves (nil = follow the keyboard).
    private(set) var pinnedTabID: UUID?
    /// Self-test only: the inspector and the status bar show the design brief's sample session, labelled as a preview.
    var testPreview = false
    /// The file open beside the terminals (DocumentViewer.swift), read again when it changes.
    private(set) var document: OpenDocument?
    /// Files are read off the main thread (a stalled network folder must not stop the terminals),
    /// each read on its own, so one that hangs holds up no later open.
    private let documentQueue = DispatchQueue(label: "com.amaraa87.termspace.document", qos: .userInitiated, attributes: .concurrent)
    /// Moves on with every open and close: a read that ends after a newer open or a close is dropped.
    private var documentGeneration = 0
    /// The generation a change check is running for (nil = none): one check at a time per open file.
    private var documentChecking: Int?
    /// Finds and reads the Claude Code session in front of the focused tab (ClaudeSession.swift).
    private(set) var sessions: ClaudeSessionMonitor!
    /// Self-test only: the processes to look for a session in, in place of the focused tab's.
    var testSessionPIDs: [pid_t]?
    private var sessionAskedFor: UUID?
    /// The Git panel's repository (GitChanges.swift): read only while that panel is open.
    let git = GitMonitor()
    /// Self-test only: the folder the Git panel shows, in place of the focused tab's.
    var testGitDirectory: String?
    /// The changed file whose diff the Git panel shows (with its repository), and that diff once read.
    private var gitSelected: GitFile?
    private var gitSelectedRoot: String?
    private var gitDiff: String?
    private(set) var palette: CommandPaletteController!
    /// The layout chooser while its sheet is up (LayoutChooser.swift). The self-test drives it.
    private(set) var layoutChooser: LayoutChooser?
    let toasts = ToastPresenter()
    /// Where the window last was outside full screen (`NSWindow.frameDescriptor`), as it is saved:
    /// a window saved in full screen comes back windowed, where it was before.
    private(set) var lastFrame: String?

    /// `saved` = this window as the last run saved it, or for New Window a copy of the front
    /// window's default layout with one workspace in it; nil = a new window with one workspace.
    /// `moved` = a workspace that left another window (Move Workspace to New Window): the window
    /// holds that one alone and starts no shell of its own.
    init(app: AppDelegate, saved: SavedWindow? = nil, adopting moved: WorkspaceController? = nil) {
        self.app = app
        super.init()
        let selfTest = SelfTest.requestedDir
        let perf = Perf.requestedDir
        let headless = selfTest != nil || perf != nil
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Termspace"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // An empty toolbar in the compact style: it makes the system's title strip as high as
        // our title bar (40 pt) and centres the traffic lights in it, on one line with the
        // bar's controls. Without it the strip is 32 pt and the lights sit 4 pt above that line.
        // (Measured on macOS 27. Clicks still reach the bar's buttons, and its empty parts
        // still drag the window.)
        let toolbar = NSToolbar()
        toolbar.allowsDisplayModeCustomization = false // nothing in it to show as "Icon and Text"
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none // the title bar draws its own lower edge
        // nil for "System": the window, and the parts the system draws in it (carets, menus,
        // scrollers), then follow the Mac.
        window.appearance = app.settings.appearance.nsAppearance
        window.backgroundColor = Palette.window
        window.minSize = NSSize(width: 520, height: 340)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed // each window is a window, whatever "Prefer tabs" says

        let shellCommand = perf != nil ? "/bin/zsh -f" : nil
        if let moved {
            store = WorkspaceStore(runtime: app.runtime, shellCommand: shellCommand, environment: app.terminalEnvironment, headless: headless, adopting: moved)
        } else {
            store = WorkspaceStore(runtime: app.runtime, shellCommand: shellCommand, environment: app.terminalEnvironment, headless: headless, window: saved)
        }
        store.onLayoutChange = { [weak self] in self?.app.scheduleSave() }
        // Last tab of the last workspace closed (the user already confirmed it). With other windows
        // open only this one goes; the last window quits without asking again.
        store.onEmpty = { [weak self] in
            guard let self else { return }
            if app.windows.contains(where: { $0 !== self }) { app.windowClosed(self); return }
            // Self-test: proof for the runner that this path, and nothing else, ended the app.
            if let dir = selfTest { try? "quit-by-itself".write(to: dir.appendingPathComponent("lasttab.txt"), atomically: true, encoding: .utf8) }
            app.skipQuitConfirmation = true
            NSApp.terminate(nil)
        }
        window.delegate = self

        sidebar = SidebarHost(rootView: SidebarView())
        inspector = InspectorHost(rootView: InspectorView())
        // The app's Claude Code folders: test and measurement runs never read the user's (a test names its own).
        sessions = ClaudeSessionMonitor(folders: app.claudeFolders)
        // A self-test does look for Codex: a Codex is read only from the session file a tab's own
        // process writes, so only the test's stand-in Codex (and its hand-made file) is ever read.
        sessions.readsOtherTools = perf == nil
        sessions.onChange = { [weak self] in self?.refreshStatusBar() } // which also refreshes the inspector
        git.onChange = { [weak self] in self?.gitChanged() }
        content = WindowContentView(paneArea: store.container, sidebar: sidebar, inspector: inspector, toasts: toasts.host)
        let bar = content.titleBar
        // Weak: a closed window can still be called while AppKit lets it go.
        bar.onSelectWorkspace = { [weak self] id in if let store = self?.store, let ws = store.all.first(where: { $0.id == id }) { store.select(ws) } }
        bar.onNewWorkspace = here { $0.newWorkspace(nil) }
        bar.onOpenFolder = here { $0.openFolder(nil) }
        bar.onToggleSidebar = here { $0.toggleSidebar(nil) }
        bar.onToggleInspector = { [weak self] in self?.toggleInspector(nil) }
        bar.onNewTerminal = here { $0.newTab(nil) }
        bar.onOpenSettings = here { $0.showSettings(nil) }
        bar.onOpenUsage = { [weak self] in self?.openInspector(.session, .usage) }
        // Where the sidebar sits is remembered. Test and measurement runs start from the defaults
        // and save nothing, so they neither depend on nor change the user's setup.
        savesLayout = !headless
        if !headless {
            let defaults = UserDefaults.standard
            defaults.register(defaults: ["sidebarVisible": true, "sidebarWidth": Double(content.sidebarWidth), "inspectorVisible": true])
            content.sidebarVisible = defaults.bool(forKey: "sidebarVisible")
            content.sidebarOnRight = defaults.bool(forKey: "sidebarOnRight")
            content.sidebarWidth = defaults.double(forKey: "sidebarWidth")
            content.inspectorVisible = defaults.bool(forKey: "inspectorVisible")
            inspectorTab = defaults.string(forKey: "inspectorTab").flatMap(InspectorTab.init) ?? .session
            inspectorFlags = Set(defaults.stringArray(forKey: "inspectorFolded") ?? [])
            inspectorWidths = InspectorWidth.decode(defaults.object(forKey: "inspectorWidths"))
            applyInspectorWidth()
            content.onSidebarChange = { [weak self] in
                guard let self else { return }
                defaults.set(content.sidebarVisible, forKey: "sidebarVisible")
                defaults.set(content.sidebarOnRight, forKey: "sidebarOnRight")
                defaults.set(Double(content.sidebarWidth), forKey: "sidebarWidth")
                // Over the terminals it starts closed every time: Beside's choice is kept for Beside.
                if !content.inspectorOver { defaults.set(content.inspectorVisible, forKey: "inspectorVisible") }
                defaults.set(inspectorTab.rawValue, forKey: "inspectorTab")
                // Folded sections, the subagent switch and the side-by-side diff are remembered; opened details are not.
                defaults.set(inspectorFlags.filter { $0.hasPrefix("collapsed.") || $0 == "open.includeSubagents" || $0 == "diff.split" }.sorted(), forKey: "inspectorFolded")
                defaults.set(inspectorWidths, forKey: "inspectorWidths")
            }
        }
        // Outside the block above, so test runs drag the edge too; they still save nothing.
        content.onInspectorResize = { [weak self] width in
            guard let self else { return }
            inspectorWidths[inspectorWidthMode.rawValue] = width // nil (a double-click) forgets it
            applyInspectorWidth()
            content.onSidebarChange?()
        }
        // Over the terminals it starts closed: open, it would cover them in every window that comes back.
        content.inspectorOver = app.settings.inspectorPlacement == .over
        if content.inspectorOver { content.inspectorVisible = false }
        content.onDismissInspector = { [weak self] animated in self?.hideInspector(animated: animated, keyboardAfterClick: true) }
        inspector.takesEscape = { [weak self] in self.map { $0.content.inspectorOver && $0.content.inspectorShown } ?? false }
        inspector.onEscape = { [weak self] in self?.hideInspector(animated: false) }
        // Measurements keep the full-width terminal area their recorded numbers were taken with.
        if perf != nil { content.sidebarVisible = false; content.inspectorVisible = false }
        store.onChange = { [weak self] in
            self?.reloadBranches()
            self?.workspacesChanged()
            self?.refreshPaneHeaders() // their chips carry the workspace's name
        }
        store.onTabClosed = { [weak self] tab in
            self?.app.statusFolder.forget(tab.id)
            if self?.pinnedTabID == tab.id { self?.pinnedTabID = nil } // a pinned tab that closed lets the inspector follow again
        }
        // The command that ran in a tab's shell has ended, so no Claude Code is in front there:
        // what its status line last said goes. That also covers a session that ended without
        // saying so (it was killed) and a status line run that wrote after its session's end.
        // ponytail: a Claude Code put in the background with Ctrl+Z counts as ended too; its
        // status is back with its next status line run after `fg`. Shells without integration
        // send no such mark, and there the status stays until the session's own end. And a
        // status line run that is only scheduled after this can still bring the document back;
        // it then goes when the next command in that shell ends. Telling ended sessions apart
        // by id would close that, but a resumed session keeps its id.
        store.onCommandFinished = { [weak self] tab in
            self?.app.statusFolder.forget(tab.id)
            self?.refreshStatusBar()
        }
        store.onStatusChange = { [weak self] in self?.refreshStatusBar() }
        // Each part of the status bar opens the inspector where it is explained.
        content.statusBar.onOpen = { [weak self] tab, section in self?.openInspector(tab, section) }
        content.statusBar.onShowAttention = { [weak self] in
            guard let app = self?.app else { return }
            // The most pressing one first, in any window: a notification before a bell.
            let waiting = app.allTabs.filter { $0.attention != Attention.none }
            if let tab = waiting.max(by: { $0.attention.rawValue < $1.attention.rawValue }) { app.goToTab(tab.id) }
        }
        toasts.onActivate = { [weak self] id in self?.app.goToTab(id) }
        store.onNotification = { [weak self] tab, title, body in
            guard let self else { return }
            // A notification without a title of its own goes under the tab's name, in this window.
            app.announce(Toast(id: UUID(), tabID: tab.id, title: title.isEmpty ? tab.displayTitle : title, body: body), in: self)
        }
        store.onAttentionChange = { [weak self] tab in
            // Looked at, or closed: its toast has nothing left to say.
            if tab.attention == .none { self?.toasts.dismiss(tabID: tab.id) }
            self?.workspacesChanged() // the marks on the sidebar's rows
            self?.app.refreshStatusBar() // every window's count of what waits
        }
        store.onActivityChange = { [weak self] _ in self?.workspacesChanged() } // the rows' spinners and the footer's count
        reloadBranches()
        workspacesChanged()
        refreshPaneHeaders() // the first workspace got its name after its header was made
        window.contentView = content
        // Straight from the other window into this one, which it now is in (see `attach`).
        if let moved { store.attach(moved) }
        palette = CommandPaletteController(parent: window)
        palette.commands = { [weak self] in self?.app.paletteCommands() ?? [] }
        // The palette closed: the keyboard goes back to the terminal.
        palette.onClose = { [weak self] in
            if let ws = self?.workspace, let tab = ws.focusedTab { ws.focus(tab) }
        }
        // show(), not toggle(): a click on the pill while the palette is open has already closed
        // it (it is a click outside the palette), so this opens it fresh.
        bar.onOpenPalette = { [weak self] in self?.palette.show() }
        window.center() // the app puts a saved or new window where it goes (AppDelegate)
        noteFrame()
    }

    /// A click on one of this window's own buttons: the app's command, on this window.
    private func here(_ command: @escaping (AppDelegate) -> Void) -> () -> Void {
        { [weak self] in
            guard let self else { return }
            app.front = self
            command(app)
        }
    }

    /// This window as it is kept for the next launch: where it is now (its screen too), or in
    /// full screen where it last was outside it.
    var saved: SavedWindow {
        var saved = store.saved
        saved.frame = window.styleMask.contains(.fullScreen) ? lastFrame : window.frameDescriptor
        return saved
    }

    /// Puts the window where a saved `frameDescriptor` says, on the display it overlaps most
    /// (`SavedLayout.placement`). Not AppKit's own reading: that compares with the window's screen,
    /// which a window not shown yet does not have, and then fits the frame to the main screen
    /// instead (seen with two displays: a window saved on the built-in one came back on the other).
    /// A damaged rectangle leaves the window centred.
    func place(at descriptor: String) {
        if let rect = SavedLayout.placement(descriptor, minSize: window.minSize, screens: NSScreen.screens.map(\.visibleFrame)) {
            window.setFrame(rect, display: false)
        }
    }

    /// Remembers where the window is, unless it is in full screen.
    func noteFrame() {
        if !window.styleMask.contains(.fullScreen) { lastFrame = window.frameDescriptor }
    }

    /// This window's share of a tick of the app's session timer (AppDelegate), the `ticks`th.
    // ponytail: every window looks every tick (a session look, and `git status` every other one
    // while its inspector shows). Fine for a few windows; skip windows behind if many cost too much.
    func tick(_ ticks: Int) {
        self.lookForSession(force: true)
        self.reloadDocumentIfChanged()
        // A repository is looked at every other tick (3 s): `git status` costs more than a session look.
        if ticks % 2 == 0 { self.lookForGit() }
    }

    /// The last window's close button means quit, and the quit check runs before anything closes,
    /// so "Cancel" keeps the window and its shells. With other windows open it closes this one,
    /// after a question when something runs in it; its terminals end, the others stay.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard app.windows.contains(where: { $0 !== self }) else { NSApp.terminate(nil); return false }
        let busy = store.all.flatMap { $0.groups.flatMap(\.tabs) }.filter(\.surface.needsConfirmClose).count
        guard busy > 0 else { closeAll(); return false }
        guard window.attachedSheet == nil else { return false }
        // A sheet, not a modal: a restart or log out quits the app without waiting for an answer.
        let alert = NSAlert()
        alert.messageText = "Close this window?"
        alert.informativeText = busy == 1 ? "A process is still running in one of its terminals. Closing the window will end it."
            : "Processes are still running in \(busy) of its terminals. Closing the window will end them."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.closeAnswered() }
        }
        return false
    }

    /// "Close" to the question above. The other windows may have closed while it asked: this one
    /// is then the last, and closing it means quit (already agreed to), which keeps its arrangement.
    func closeAnswered() {
        guard app.windows.contains(where: { $0 !== self }) else {
            app.skipQuitConfirmation = true
            NSApp.terminate(nil)
            return
        }
        closeAll()
    }

    /// Ends every terminal in the window without asking. The window goes with the last one
    /// (`store.onEmpty`).
    func closeAll() {
        for ws in store.all { ws.closeAll() } // a copy of the list: each closed workspace leaves it
    }

    /// The window has closed for good (AppDelegate.windowClosed). AppKit can still call into it
    /// while it lets the window go, so nothing of it is reached any more.
    func tearDown() {
        window.delegate = nil // first: the palette closing gives this window the keyboard back
        palette.close()
        // A sheet still up (the window's last shell ended under the layout chooser, or under a
        // question) ends as cancelled, so its completion runs: the chooser lets go of its key
        // monitor, and every sheet's completion acts only on its first button or on a window
        // that is still open.
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        window.orderOut(nil)
        window.contentView = nil
    }

    /// The user is now in this window (unless it has closed meanwhile).
    func windowDidBecomeKey(_ notification: Notification) { if app.isOpen(self) { app.front = self } }

    /// Moved or resized: kept for the next launch.
    func windowDidMove(_ notification: Notification) { noteFrame(); app.scheduleSave() }
    func windowDidResize(_ notification: Notification) { noteFrame(); app.scheduleSave() }

    /// Full screen: the system keeps a window's toolbar on screen there, in a strip of its own
    /// that would lie over our title bar. Ours is empty, so it comes and goes with the menu bar.
    /// (That is only allowed where the menu bar hides too.) Written from the documentation;
    /// nobody has looked at it on a screen yet.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        proposedOptions.isSuperset(of: [.fullScreen, .autoHideMenuBar]) ? proposedOptions.union(.autoHideToolbar) : proposedOptions
    }

    /// Minimised, covered, or back in sight. Coming back, the tab in front is being looked at again.
    func windowDidChangeOcclusionState(_ notification: Notification) { workspace?.lookedAt() }

    /// A workspace left this window for another: nothing here points at its tabs any more. The
    /// inspector follows the keyboard again if one of them was pinned, and their toasts go (their
    /// marks go with the tabs, to the other window). The caller refreshes every window's bar and
    /// inspector once the other window is listed.
    func workspaceLeft(_ ws: WorkspaceController) {
        let ids = Set(ws.groups.flatMap(\.tabs).map(\.id))
        if let id = pinnedTabID, ids.contains(id) { pinnedTabID = nil }
        ids.forEach(toasts.dismiss(tabID:))
    }

    /// Every pane header takes the workspace's name and its folder's branch as they are now.
    func refreshPaneHeaders() {
        for ws in store.all { for group in ws.groups { ws.view(for: group)?.refresh() } }
    }

    /// Asks for every branch the app shows to be read again (in the background, see `GitBranches`).
    func reloadBranches() { store.all.forEach { $0.reloadBranches() } }

    /// The tab the inspector and the status bar show: the pinned one while it is open, else the one with the keyboard.
    var inspectedTab: Tab? {
        if let id = pinnedTabID, let tab = store.all.lazy.flatMap({ $0.groups.flatMap(\.tabs) }).first(where: { $0.id == id }) { return tab }
        return workspace?.focusedTab
    }

    /// A tab's folder: its shell's, else its own workspace's (a pinned tab can be in another workspace).
    func folder(of tab: Tab) -> String? {
        tab.directory ?? store.all.first { $0.groups.contains { $0.tabs.contains { $0 === tab } } }?.workingDirectory
    }

    /// What the status bar says: the inspected tab's session, from the same state as the inspector.
    func refreshStatusBar() {
        guard let content, workspace != nil else { return }
        var state = StatusBarView.State()
        var p = inspectorState().presentation
        // Git is read only while the inspector is on screen; otherwise the branch the app keeps
        // up to date for every folder (an old look would keep a branch switched since).
        if !content.inspectorShown || !p.gitKnown, !p.remote, let folder = gitDirectory { (p.branch, p.commit) = (GitBranches.shared.known(folder), nil) }
        state.presentation = p
        state.attention = app.attentionCount // in every window
        state.chrome = Palette.current
        state.usageStyle = app.settings.usageStyle
        state.usageColor = app.settings.usageColor.flatMap { ThemeColor(hex: $0) }
        content.statusBar.state = state
        // The title bar's usage icons: the tab's own, or else this window's last reading until it resets.
        let gauges = UsageGauges.of(p)
        lastGauges = UsageGauges.last(after: gauges, forwarded: p.forwardedFrom != nil, last: lastGauges)
        var bar = content.titleBar.state
        (bar.gauges, bar.usageStyle, bar.usageColor) = (UsageGauges.shown(current: gauges, last: lastGauges, now: Date()), state.usageStyle, state.usageColor)
        content.titleBar.state = bar
        lookForSession(force: false)
        refreshInspector()
    }

    /// Asks for the Claude Code session in front of the focused tab: always on the timer, and at
    /// once when the focus has moved to another tab.
    private func lookForSession(force: Bool) {
        guard let sessions, let tab = inspectedTab else { return }
        guard force || sessionAskedFor != tab.id else { return }
        if sessionAskedFor != tab.id { lookForGit() } // the focus moved: its folder's repository too
        sessionAskedFor = tab.id
        sessions.refresh(pids: testSessionPIDs ?? (tab.showsAsRemote ? [] : tab.surface.foregroundProcesses), key: tab.id)
    }

    /// The folder Git is about: the inspected tab's (a remote tab's is on another machine).
    private var gitDirectory: String? {
        guard let tab = inspectedTab else { return nil }
        return testGitDirectory ?? (tab.showsAsRemote ? nil : folder(of: tab))
    }

    /// Reads the repository again, while the inspector is on screen (its Session tab shows the changes too).
    private func lookForGit() {
        guard content?.inspectorShown == true, !testPreview else { return }
        git.refresh(directory: gitDirectory)
    }

    /// A look finished: an open diff is read again (the file may have changed with the same counts),
    /// and closes when its file is no longer changed or the repository is another one.
    private func gitChanged() {
        if let selected = gitSelected {
            if let now = git.status?.files.first(where: { $0.id == selected.id }), git.status?.root == gitSelectedRoot {
                showDiff(now, keepOld: true)
            } else {
                gitSelected = nil
                gitDiff = nil
                narrowReview()
            }
        }
        refreshInspector()
    }

    /// Opens a changed file's diff in the Git panel (nil closes it).
    private func showDiff(_ file: GitFile?, keepOld: Bool = false) {
        if file == nil { narrowReview() }
        gitSelected = file
        gitSelectedRoot = file == nil ? nil : git.status?.root
        if !keepOld { gitDiff = nil }
        refreshInspector()
        guard let file, let root = git.status?.root else { return }
        git.diff(file, root: root) { [weak self] text in
            guard let self, gitSelected?.id == file.id, gitSelectedRoot == root else { return }
            gitDiff = text ?? "Git could not show this file's changes."
            refreshInspector()
        }
    }

    /// What the inspector and the status bar show for the inspected tab. A look made for another
    /// tab or folder is not shown.
    private func inspectorState() -> InspectorState {
        let tab = inspectedTab
        var state = InspectorState()
        state.tab = inspectorTab
        state.snapshot = sessions.key == tab?.id ? sessions.snapshot : nil
        state.extras.codex = sessions.key == tab?.id ? sessions.codex : nil
        state.status = tab.flatMap { app.statusFolder.statuses[$0.id] }
        state.waiting = tab?.attention == .notification
        state.working = tab?.isWorking ?? false
        // To the minute: plan windows need no finer, and the view is not redrawn every look.
        state.now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)
        state.gitLook = git.directory == gitDirectory ? git.look : nil
        state.gitSelected = gitSelected?.id
        state.gitDiff = gitDiff
        state.gitExpanded = gitExpanded
        let remote = tab?.showsAsRemote == true
        state.remoteHost = remote ? tab?.ssh : nil
        // Only filled in here: which source speaks for the tab is `make`'s to decide (a local status
        // document or transcript outranks a frame).
        state.extras.remoteStatus = tab?.remoteStatus
        state.extras.remoteAt = tab?.remoteStatusAt
        state.extras.remoteHost = tab?.remoteStatus == nil ? nil : state.remoteHost ?? "remote host"
        // Joined by the transcript's session id; `make` shows it only for a local transcript.
        state.extras.telemetry = state.snapshot.flatMap { app.telemetryUsage[$0.ref.sessionID] }
        state.extras.telemetryState = .of(on: app.settings.claudeTelemetry && app.telemetryAllowed, conflict: app.telemetryConflict, running: app.telemetry != nil, received: state.extras.telemetry != nil)
        state.folder = remote ? nil : tab.flatMap(folder(of:)).map { ($0 as NSString).abbreviatingWithTildeInPath }
        state.tabTitle = tab?.displayTitle
        state.pinned = pinnedTabID != nil && tab?.id == pinnedTabID ? tab?.displayTitle : nil
        state.flags = inspectorFlags
        state.query = toolsQuery
        state.jump = inspectorJump
        state.document = document
        if testPreview {
            let sample = SessionPresentation.preview(now: Date())
            (state.snapshot, state.status, state.gitLook) = (sample.snapshot, sample.status, .repository(sample.git))
            (state.waiting, state.working, state.remoteHost, state.folder, state.preview) = (false, true, nil, "~/demo/example-project", true)
            if state.gitSelected != nil { state.gitDiff = Self.previewDiff }
        }
        return state
    }

    /// The diff the design preview shows (the brief's sample file).
    static let previewDiff = """
    diff --git a/Sources/SessionInspectorView.swift b/Sources/SessionInspectorView.swift
    @@ -42,7 +42,15 @@ struct SessionInspectorView: View {
         var body: some View {
             Group {
                 if let session = store.currentSession {
    -                Text("No session")
    +                VStack(alignment: .leading, spacing: 12) {
    +                    Text(session.displayName)
    +                        .font(.headline)
    +
    +                    ContextMeter(usage: session.contextUsage)
    +
    +                    TaskProgressList(steps: session.steps)
    +                }
                 } else {
                     Text("Select a session to inspect")
                         .foregroundStyle(.secondary)
                 }
             }
    """

    /// Shows a text or Markdown file beside the terminals, in the inspector's column. A relative
    /// path is taken from the inspected tab's folder (where Claude Code wrote it).
    func openDocument(_ path: String) {
        let base = inspectedTab.flatMap(folder(of:)) ?? NSHomeDirectory()
        let full = (path as NSString).expandingTildeInPath
        let target = full.hasPrefix("/") ? full : (base as NSString).appendingPathComponent(full)
        keyboardBackFromInspector() // the old file's text or Tools' search goes away under it
        documentGeneration += 1
        let generation = documentGeneration
        document = OpenDocument(path: target, loading: true)
        inspectorJump = nil
        if !content.inspectorShown { toggleInspector(nil) }
        applyInspectorWidth()
        refreshInspector()
        documentQueue.async {
            let read = OpenDocument.read(target)
            Task { @MainActor [weak self] in
                guard let self, documentGeneration == generation else { return } // closed or opened again meanwhile
                document = read
                refreshInspector()
            }
        }
    }

    /// A closed (or gone) diff takes the wider review width with it.
    private func narrowReview() {
        guard gitExpanded else { return }
        gitExpanded = false
        applyInspectorWidth() // an open file keeps its own
    }

    /// The width the inspector asks for in what it shows now, and where a drag of its edge stops.
    /// What it shows can change under a drag (a look at Git closes the diff, an agent opens a
    /// file), and so can its side (Move Sidebar): that drag ends here, or its mouse-up would keep
    /// a width the user never chose.
    private func applyInspectorWidth() {
        content.endInspectorDrag()
        let mode = inspectorWidthMode
        content.inspectorWidth = CGFloat(InspectorWidth.width(mode, saved: inspectorWidths))
        content.inspectorDragFloor = CGFloat(InspectorWidth.dragFloor(mode, saved: inspectorWidths))
    }

    func closeDocument() {
        keyboardBackFromInspector() // its text may have had the keyboard; it goes back to the terminal
        documentGeneration += 1
        document = nil
        inspectorJump = nil // the tab's scroll view comes back at its top, not at an old jump
        applyInspectorWidth()
        refreshInspector()
    }

    /// The open file changed on disk (Claude Code wrote it again): read it again, same view.
    /// One check at a time, off the main thread.
    private func reloadDocumentIfChanged() {
        let generation = documentGeneration
        guard let doc = document, !doc.loading, documentChecking != generation else { return }
        documentChecking = generation
        documentQueue.async {
            let changed = OpenDocument.stamp(doc.path) != doc.stamp
            let read = changed ? OpenDocument.read(doc.path, raw: doc.raw) : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                if documentChecking == generation { documentChecking = nil }
                guard let read, documentGeneration == generation, document?.stamp == doc.stamp else { return }
                if read.text == nil { keyboardBackFromInspector() } // the file went away: its text view goes too
                document = OpenDocument(path: read.path, text: read.text, problem: read.problem, stamp: read.stamp, raw: document?.raw ?? read.raw)
                refreshInspector()
            }
        }
    }

    /// Opens the inspector on a tab, scrolled to a section (the status bar's parts, the summary rows).
    func openInspector(_ tab: InspectorTab, _ section: InspectorSection? = nil) {
        if !content.inspectorShown { toggleInspector(nil) } // also where a narrow window stepped it aside
        selectInspectorTab(tab)
        if let section {
            inspectorFlags.remove("collapsed.\(section.rawValue)")
            content.onSidebarChange?() // the unfolded section is remembered too
            jumpSerial += 1
            inspectorJump = InspectorState.Jump(section: section, serial: jumpSerial)
            refreshInspector()
        }
    }

    func selectInspectorTab(_ tab: InspectorTab) {
        if tab != .tools { keyboardBackFromInspector() } // leaving Tools' search (a closing file does its own, below)
        if document != nil { closeDocument() } // a jump to a tab ends the file view
        inspectorJump = nil // a tab picked by hand opens at its top; `openInspector` sets a jump after this
        let changed = tab != inspectorTab
        inspectorTab = tab
        if tab != .git { gitExpanded = false }
        applyInspectorWidth()
        content.onSidebarChange?()
        refreshInspector()
        if tab == .git { git.retry() } // opening Git is asking again
        if changed || tab == .git { lookForGit() }
    }

    /// Shows the inspected tab's session in the inspector.
    func refreshInspector() {
        guard let inspector, let content else { return }
        var view = InspectorView(state: inspectorState())
        view.select = { [weak self] tab in self?.selectInspectorTab(tab) }
        view.jump = { [weak self] tab, section in self?.openInspector(tab, section) }
        view.toggle = { [weak self] flag in
            guard let self else { return }
            if flag == "document.raw" { document?.raw.toggle(); refreshInspector(); return }
            if inspectorFlags.contains(flag) { inspectorFlags.remove(flag) } else { inspectorFlags.insert(flag) }
            content.onSidebarChange?()
            refreshStatusBar()
        }
        view.setQuery = { [weak self] text in self?.toolsQuery = text; self?.refreshInspector() }
        view.pin = { [weak self] in
            guard let self, let tab = inspectedTab else { return }
            pinnedTabID = tab.id
            refreshStatusBar()
        }
        view.unpin = { [weak self] in
            self?.pinnedTabID = nil
            self?.lookForSession(force: true)
            self?.lookForGit()
            self?.refreshStatusBar()
        }
        view.expandReview = { [weak self] in
            guard let self else { return }
            gitExpanded.toggle()
            applyInspectorWidth()
            refreshInspector()
        }
        view.openSetup = here { $0.installClaudeCodeIntegration(nil) }
        view.selectFile = { [weak self] file in self?.showDiff(file) }
        view.openFile = { [weak self] path in self?.openDocument(path) }
        view.closeDocument = { [weak self] in self?.closeDocument() }
        view.chrome = Palette.current
        if view.state != inspector.rootView.state || view.chrome != inspector.rootView.chrome {
            inspector.rootView = view
        }
    }

    /// Redraws everything that lists workspaces: the sidebar, the title, the Dock badge and, for
    /// the window in front, the Workspace menu.
    func workspacesChanged() {
        var view = SidebarView()
        view.items = store.all.map {
            SidebarItem(id: $0.id, name: $0.name, path: (($0.workingDirectory ?? "~") as NSString).abbreviatingWithTildeInPath,
                        branch: GitBranches.shared.known($0.workingDirectory ?? NSHomeDirectory()), attention: $0.attention.rawValue,
                        working: $0.workingTabs, waiting: $0.groups.flatMap(\.tabs).filter { $0.attention == .notification }.count,
                        color: $0.color, group: $0.sidebarGroup.map { SidebarGroup(id: $0.id, name: $0.name, color: $0.color, collapsed: $0.collapsed) },
                        repo: GitBranches.shared.repository($0.workingDirectory ?? NSHomeDirectory()))
        }
        view.tools = app.settings.pinnedCommands
        app.updateBadge()
        view.currentID = store.current.id
        // Weak: the sidebar keeps these, and a closed window can still be called while AppKit lets it go.
        let find = { [weak self] (id: UUID) in self?.store.all.first { $0.id == id } }
        view.select = { [weak self] id in if let ws = find(id) { self?.store.select(ws) } }
        view.add = { [weak self] in self?.newWorkspace() }
        view.rename = { [weak self] id, name in
            guard let store = self?.store else { return }
            if let ws = find(id) { store.rename(ws, to: name) } else if let group = store.sidebarGroups.first(where: { $0.id == id }) { store.rename(group, to: name) }
        }
        view.close = { [weak self] id in if let ws = find(id) { self?.store.close(ws) } }
        view.editingEnded = { [weak self] in if let ws = self?.workspace, let tab = ws.focusedTab { ws.focus(tab) } }
        view.act = { [weak self] in self?.sidebarCommand($0) }
        var bar = content.titleBar.state
        bar.workspaces = view.items
        bar.currentID = view.currentID
        content.titleBar.state = bar
        // Last of what uses `view`: showing it can end a rename, which saves a name and runs this
        // function again. Everything below reads the store.
        sidebar.show(view)
        refreshStatusBar()

        // The Workspace menu is the front window's (⌘1…⌘9 select there); the Window menu names
        // every window's workspace on screen.
        if app.front == nil || app.front === self { app.rebuildWorkspaceMenu(store) }
        app.rebuildWindowMenu()
    }

    /// A new workspace in this window, from every way of making one (the sidebar's + and empty
    /// space, ⌘N, the menu and the palette, the switcher, Open Folder): in the window's default
    /// layout without asking; with no default, or with `choose` (New Workspace with Layout…),
    /// after the layout chooser. `directory` nil = home.
    // One chooser at a time: a second call while this window's is up does nothing (a click on the
    // + as the sheet attaches would queue another). No check for any other sheet: every way in but
    // one is shut while one is up (the menu's gate, and a sheet takes its window's clicks), and the
    // one left is Open Folder, whose panel is still attached when it calls this. AppKit shows the
    // chooser when the panel has gone; a check for a sheet would drop that workspace.
    // ponytail: Open Folder follows the window's default with no way to choose; add Open Folder
    // with Layout… if that bites.
    func newWorkspace(directory: String? = nil, choose: Bool = false) {
        if !choose, let layout = store.newWorkspaceLayout { store.add(directory: directory, layout: layout); return }
        guard layoutChooser == nil else { return }
        let chooser = LayoutChooser(folder: directory, choice: LayoutChoice(entries: PaneLayout.choices(
            default: store.newWorkspaceLayout, current: PaneLayout(workspace.saved.root), currentName: workspace.name),
            default: store.newWorkspaceLayout))
        layoutChooser = chooser
        chooser.present(on: window) { [weak self] picked in
            guard let self else { return }
            layoutChooser = nil
            guard app.isOpen(self) else { return }
            // Cancel: nothing opens and nothing changes. The keyboard goes back to the terminal
            // only when no view holds it: a name being typed in the sidebar stays open as it is
            // (the terminal taking the keyboard would end the field and keep the name).
            guard let picked else { if window.firstResponder === window, let tab = workspace.focusedTab { workspace.focus(tab) }; return }
            store.newWorkspaceLayout = picked.newDefault
            store.add(directory: directory, layout: picked.opened)
        }
    }

    /// What the sidebar's menus and drops ask for. An id is looked up when the command runs: a
    /// workspace that closed, or a group that ended, while its menu was open (or during a drag) is
    /// not found, and nothing happens. A group just made is named at once: its name field opens.
    func sidebarCommand(_ command: SidebarCommand) {
        let find = { (id: UUID) in self.store.all.first { $0.id == id } }
        let group = { (id: UUID) in self.store.sidebarGroups.first { $0.id == id } }
        switch command {
        case .rename(let id): sidebar.rootView.beginRename(id)
        case .close(let id): if let ws = find(id) { store.close(ws) }
        case .color(let id, let color):
            if let ws = find(id) { store.setColor(color, of: ws) } else if let g = group(id) { store.setColor(color, of: g) }
        case .newGroup(let id): if let ws = find(id), let made = store.move(ws, .newGroup) { sidebar.rootView.beginRename(made.id) }
        case .join(let id, let target):
            // Into a group, or with a workspace in none: a new group of the two.
            let move: SidebarOrder.Move<UUID>? = group(target).map { .into($0.id) } ?? store.all.firstIndex { $0.id == target }.map { .with($0) }
            if let ws = find(id), let move, let made = store.move(ws, move) { sidebar.rootView.beginRename(made.id) }
        case .leave(let id): if let ws = find(id) { store.move(ws, .out) }
        case .tool(let command): typeTool(command)
        case .ungroup(let id): if let g = group(id) { store.ungroup(g) }
        case .fold(let id): if let g = group(id) { store.setCollapsed(!g.collapsed, of: g) }
        case .step(let id, let by):
            // A group moves whole, by its first workspace.
            if let ws = find(id) { store.move(ws, by < 0 ? .up : .down) }
            else if let g = group(id), let first = store.all.first(where: { $0.sidebarGroup === g }) { store.move(first, by < 0 ? .groupUp : .groupDown) }
        case .drop(let id, let target, let below):
            // Where it was dropped, found again: a workspace's row, a group's header (above the
            // group's first workspace), or with no target the empty space. A row that went meanwhile
            // is not found, and nothing moves. A group moves whole, by its first workspace.
            let dragged = find(id), whole = dragged == nil ? group(id).flatMap { g in store.all.first { $0.sidebarGroup === g } } : nil
            guard let ws = dragged ?? whole else { return }
            let row: SidebarOrder.Row?
            if let target {
                if let at = store.all.firstIndex(where: { $0.id == target }) { row = .workspace(at, indented: false) }
                else if let g = group(target), let first = store.all.firstIndex(where: { $0.sidebarGroup === g }) { row = .header(first) }
                else { return }
            } else { row = nil }
            store.move(ws, whole == nil ? .drop(row, below: below) : .dropGroup(row, below: below))
        }
    }

    /// Workspace › Start Claude Here and Start Codex Here: a new tab in the workspace on screen,
    /// with `claude` or `codex` typed at its first prompt, never run.
    func startClaudeHere() { startHere(AIResume.claude) }
    func startCodexHere() { startHere(AIResume.codex) }

    /// A pinned tool's button: `command` typed at the cursor of the focused tab while Claude Code runs
    /// there and waits for you (its own `sessions/<pid>.json` is found for the tab's job now, not
    /// busy), never run. Anywhere else, or while it works, nothing is typed; a toast says why.
    func typeTool(_ command: String) {
        guard ClaudeTools.allowsCommand(command), let ws = workspace, let tab = ws.focusedTab else { return }
        let pids = tab.surface.foregroundProcesses
        // Its folder may have appeared after launch: read them again before saying no.
        if !tab.showsAsRemote, ClaudeSessions.find(pids: pids, in: app.claudeFolders) == nil { app.rereadClaudeFolders() }
        guard !tab.showsAsRemote, let session = ClaudeSessions.find(pids: pids, in: app.claudeFolders) else {
            app.announce(Toast(id: UUID(), tabID: UUID(), title: "Couldn't find Claude Code in this tab",
                               body: "\(command) is typed only where Claude Code runs. Click it with that tab in front.", lines: 2), in: self)
            return
        }
        // Only at its prompt: while it works it may ask a question that a key answers. No status
        // (an older Claude Code) counts as waiting.
        guard session.state == nil || session.state == "idle" else {
            app.announce(Toast(id: UUID(), tabID: UUID(), title: "Claude Code is working in this tab",
                               body: "\(command) is typed when it waits for you, so no key lands in a question it asks.", lines: 2), in: self)
            return
        }
        tab.surface.type(command, run: false)
        ws.focus(tab)
    }

    private func startHere(_ program: String) {
        let ws = workspace!
        guard let tab = ws.addTab() else { return } // the workspace already said why
        ws.typeAtFirstPrompt((NewTask.word(program), false), in: tab)
    }

    @objc func moveSidebar(_ sender: Any?) {
        applyInspectorWidth() // a drag of the inspector's edge ends here: the rest of it would measure from the other side
        content.sidebarOnRight.toggle()
        refreshInspector()
    }
    /// Over or beside the terminals. Beside again, it comes back as Beside last had it: Over saves
    /// nothing about it (test runs, which save nothing, keep what is on screen).
    func placeInspector(over: Bool) {
        guard over != content.inspectorOver else { return }
        if !over, savesLayout {
            let visible = UserDefaults.standard.bool(forKey: "inspectorVisible")
            if !visible { keyboardBackFromInspector() } // hiding its search field would leave the keyboard nowhere
            content.inspectorVisible = visible
        }
        content.inspectorOver = over
    }

    /// On screen: hides it. Otherwise shows it, and where the window is too narrow for it the
    /// sidebar makes room (the window's smallest width always fits the inspector without the sidebar).
    @objc func toggleInspector(_ sender: Any?) {
        // Over the terminals a pointer slides it; a key (the shortcut) shows or hides it at once.
        let animated = NSApp.currentEvent.map { $0.type != .keyDown } ?? false
        if content.inspectorShown { return hideInspector(animated: animated) }
        content.setInspector(visible: true, animated: animated)
        content.layoutSubtreeIfNeeded()
        if !content.inspectorShown { content.sidebarVisible = false }
        lookForGit() // what it shows from before it was hidden may be old
        refreshStatusBar()
    }

    /// `keyboardAfterClick`: closed by a click in the terminals. A left click in the active window
    /// moves the keyboard to the terminal clicked and is kept from the program; moved here first,
    /// the terminal would already have it and take the click as a real one. So it is moved only
    /// if it is still in the inspector once the click has gone where it goes (right and middle
    /// clicks reach the program either way).
    private func hideInspector(animated: Bool, keyboardAfterClick: Bool = false) {
        if keyboardAfterClick {
            DispatchQueue.main.async { [weak self] in self?.keyboardBackFromInspector() }
        } else {
            keyboardBackFromInspector()
        }
        content.setInspector(visible: false, animated: animated)
        applyInspectorWidth() // a drag of its edge ends with it, at the width it had
        refreshStatusBar()
    }

    /// The inspector's search field had the keyboard: it goes back to the terminal (hiding the
    /// field, or leaving Tools, would leave it nowhere).
    private func keyboardBackFromInspector() {
        guard let responder = window.firstResponder as? NSView, responder.isDescendant(of: inspector), let tab = workspace?.focusedTab else { return }
        window.makeFirstResponder(tab.surface)
    }
}
