import AppKit
import TerminalAdapter

/// One terminal tab. The session (surface) is owned here, never by a view: views only host it,
/// so a tab can move between pane groups while its process keeps running.
@MainActor
final class Tab {
    /// Also handed to the terminal as TERMSPACE_TAB_ID, so a program in it can say which tab it
    /// is in (the Claude Code plugin names its status document after it).
    let id: UUID
    /// What the shell or the program in the terminal last set.
    var title = "Terminal"
    /// A name the user typed. It wins over `title` until it is cleared.
    var customTitle: String?
    /// The host of a remote tab (see SSH.swift), nil for a plain local tab.
    var ssh: String?
    /// For a remote tab: 0 until the shell's title shows our ssh command running, 1 while it
    /// does, 2 once a later title replaced it (the server's own, or the local shell's afterwards).
    var sshTitlePhase = 0
    /// A remote tab is named after its host until something better than our own command line
    /// comes along as its title.
    var displayTitle: String { customTitle ?? (sshTitlePhase < 2 && showsAsRemote ? ssh : nil) ?? title }
    /// A restored remote tab whose shell never showed a prompt: nothing was typed, so for this
    /// session it is a plain local shell and must not carry the host's name or icon. It stays
    /// remote in the saved layout, so the next launch tries again.
    var sshNotTyped = false
    /// Whether the tab presents itself as remote (host as its name, network icon).
    var showsAsRemote: Bool { ssh != nil && !sshNotTyped }
    /// Typed into the shell when it first reports a prompt (its folder).
    var pendingInput: (text: String, run: Bool)?
    /// The Claude Code or Codex session this local tab runs, or had when it was saved
    /// (AIResume.swift). Kept with the tab in the saved layout; never set for a remote tab.
    var ai: SavedAISession?
    /// `ai` came back with the tab and its resume line is on offer at the prompt: kept until a
    /// command runs in that shell, or a look finds the session running again.
    var aiOffered = false
    /// The line could not be typed (no prompt in time): `ai` stays saved for the next launch,
    /// whatever runs here now, until a look finds a session in this tab.
    var aiNotTyped = false
    /// The process in which a look last found `ai`: while it is in the tab's job, a look that
    /// misses the session keeps it.
    /// ponytail: a pid reused inside this tab's job keeps an ended session (typed, never run) until a command finishes.
    var aiProcess: pid_t?
    /// The shell's current folder, when shell integration reports it. A restored tab starts here.
    var directory: String?
    /// Counts of trusted signals from libghostty (no text parsing). Drive badges later.
    var titleChanges = 0
    var bellCount = 0
    /// What the program in the terminal last said about its own work (OSC 9;4, as agents and
    /// build tools send it). A signal from the terminal engine, never read from the screen.
    var progress = TerminalProgress.none
    var isWorking: Bool { progress == .busy || progress == .running }
    /// The strongest signal since the user last looked at this tab. Shown as a dot on the tab and
    /// as a mark (a hand, a bell) on its workspace's row.
    var attention = Attention.none
    /// What the Termspace plugin on a remote machine last forwarded through this tab's terminal
    /// (`ClaudeStatus.frame(title:)`), and when it arrived. From the terminal stream only, never
    /// from a file, never saved; gone when the command that carried it ends.
    var remoteStatus: ClaudeStatus?
    var remoteStatusAt: Date?
    let surface: TerminalSurfaceView
    init(id: UUID, surface: TerminalSurfaceView) {
        self.id = id
        self.surface = surface
    }
}

@MainActor
final class PaneGroup {
    let id = UUID()
    var tabs: [Tab] = []
    var selectedID: UUID?
    var selected: Tab? { tabs.first { $0.id == selectedID } ?? tabs.first }
}

@MainActor
final class Split {
    /// true = side by side (vertical divider), false = stacked.
    let vertical: Bool
    var ratio: CGFloat
    var first: SplitNode
    var second: SplitNode
    init(vertical: Bool, ratio: CGFloat = 0.5, first: SplitNode, second: SplitNode) {
        self.vertical = vertical; self.ratio = ratio; self.first = first; self.second = second
    }
}

enum SplitNode {
    case group(PaneGroup)
    case split(Split)

    @MainActor var groups: [PaneGroup] {
        switch self {
        case .group(let g): [g]
        case .split(let s): s.first.groups + s.second.groups
        }
    }

    /// Replaces the leaf holding `target` with `node`.
    @MainActor func replacing(_ target: PaneGroup, with node: SplitNode) -> SplitNode {
        switch self {
        case .group(let g): return g === target ? node : self
        case .split(let s):
            s.first = s.first.replacing(target, with: node)
            s.second = s.second.replacing(target, with: node)
            return self
        }
    }

    /// Removes the leaf holding `target`; its sibling takes the parent split's place.
    @MainActor func removing(_ target: PaneGroup) -> SplitNode? {
        switch self {
        case .group(let g): return g === target ? nil : self
        case .split(let s):
            guard let a = s.first.removing(target) else { return s.second }
            guard let b = s.second.removing(target) else { return s.first }
            s.first = a; s.second = b
            return self
        }
    }
}

enum Direction { case left, right, up, down }

/// Owns one workspace's layout and sessions, and keeps the pane views in sync with it.
@MainActor
final class WorkspaceController {
    let id = UUID()
    let runtime: TerminalRuntime
    let rootView = NSView()
    private(set) var root: SplitNode
    /// Saved too, so a crash keeps which pane had the keyboard. This covers every way it moves (a
    /// click, a shortcut, a pane closing); the assignments in `init` and `restore` come before
    /// `onLayoutChange` is set, so they save nothing.
    private(set) var focusedGroup: PaneGroup { didSet { if focusedGroup !== oldValue { onLayoutChange?() } } }
    private var groupViews: [UUID: PaneGroupView] = [:]
    var shellCommand: String?
    /// Extra variables for each new terminal. Never ZDOTDIR or other shell-integration variables:
    /// libghostty applies these after it has set up integration, so they would override it.
    var environment: [String: String] = [:]
    var workingDirectory: String?
    var onEmpty: (() -> Void)?
    /// Something worth saving changed: tabs, groups, names, selection, a divider, the focused pane
    /// or a shell's folder.
    var onLayoutChange: (() -> Void)?
    /// The pane group shown alone, filling the workspace. The others wait behind it: their
    /// shells run on, they stop rendering. nil = the normal arrangement. Not saved.
    private(set) var zoomedGroup: PaneGroup?
    /// A tab started or stopped reporting work.
    var onActivityChange: ((Tab) -> Void)?
    /// A tab closed for good (its terminal is being ended).
    var onTabClosed: ((Tab) -> Void)?
    /// A command that ran in a tab's shell has ended: the shell is back at its prompt.
    var onCommandFinished: ((Tab) -> Void)?
    /// What the status bar says about this workspace may be different now: the keyboard went to
    /// another pane or tab, a shell changed folder, a remote tab turned local. Nothing to save.
    var onStatusChange: (() -> Void)?
    /// How many tabs here report that they are working.
    var workingTabs: Int { groups.flatMap(\.tabs).filter(\.isWorking).count }
    /// A tab's attention mark changed (also: a marked tab closed).
    var onAttentionChange: ((Tab) -> Void)?
    /// A tab the user is not looking at sent a desktop notification: (tab, title, body).
    var onNotification: ((Tab, String, String) -> Void)?
    /// The strongest mark among this workspace's tabs, for its row in the sidebar.
    var attention: Attention { groups.flatMap(\.tabs).map(\.attention).max() ?? .none }
    /// How many terminals of the arrangement it was opened with started here. A new workspace's
    /// layout counts too (`WorkspaceStore.add`); only the store's total at launch reads this.
    private(set) var restoredTabs = 0
    var name = "Workspace"
    /// Its own colour in the sidebar; nil = its group's, or none. Saved, and it goes with the
    /// workspace to another window.
    var color: WorkspaceColor?
    /// The sidebar group it is listed under. Set only by its window's `WorkspaceStore`, which keeps
    /// a group's workspaces next to each other in `all` and cuts this when the workspace leaves.
    var sidebarGroup: WorkspaceGroup?
    /// False while another workspace is shown. This one then stays in the window, hidden: its
    /// terminals stop rendering and never take the keyboard, and their shells keep running.
    var isShown = true {
        didSet {
            guard oldValue != isShown else { return }
            rootView.isHidden = !isShown
            if !isShown {
                // The keyboard must not stay with a terminal nobody can see.
                if let window = rootView.window, let r = window.firstResponder as? NSView, r.isDescendant(of: rootView) {
                    window.makeFirstResponder(nil)
                }
                for tab in groups.flatMap(\.tabs) { _ = tab.surface.resignFirstResponder() }
            }
            groups.forEach { view(for: $0)?.refresh() }
        }
    }
    /// Test and measurement runs: never block on a modal alert (nobody can answer it).
    var headless = false
    /// While the workspace is being made: how many of its terminals could not start. Only the
    /// first says why in an alert. The other panes of a layout, and the one more tab `init` then
    /// tries, go to the log, so a workspace that can't open asks for one click however many panes
    /// it has. It starts at 1 for a workspace made `quiet`, whose failed start was already
    /// explained: that one only logs. nil once `init` is done: from then on every failed start
    /// says why.
    private var startFailures: Int? = 0

    /// `layout` = a saved arrangement to bring back, with fresh shells in the saved folders, or a
    /// new workspace's layout (`WorkspaceStore.add`). `quiet` = a terminal that can't start while
    /// this workspace is made goes to the log only: the window's own workspaces could not start
    /// and have said why, and this is the one made in their place (`WorkspaceStore.init`).
    init(runtime: TerminalRuntime, workingDirectory: String?, shellCommand: String?, environment: [String: String] = [:],
         headless: Bool = false, layout: SavedWorkspace? = nil, quiet: Bool = false) {
        self.runtime = runtime
        self.workingDirectory = workingDirectory
        self.shellCommand = shellCommand
        self.environment = environment
        self.headless = headless // before the first tab: a failed start must not put up a modal
        if quiet { startFailures = 1 }
        let group = PaneGroup()
        root = .group(group)
        focusedGroup = group
        rootView.wantsLayer = true
        if let layout { restore(layout) }
        if groups.flatMap(\.tabs).isEmpty { addTab(to: focusedGroup) }
        startFailures = nil
    }

    // MARK: Saving and restoring the arrangement

    /// The arrangement, and each local tab's AI session (its id and folders): no process, no
    /// scrollback, no command.
    var saved: SavedWorkspace {
        func node(_ n: SplitNode) -> SavedNode {
            switch n {
            case .group(let g):
                // A restored remote tab that came back as a local shell and runs an AI session is
                // saved as that local tab: its ssh line would be typed instead of the resume line.
                return .group(tabs: g.tabs.map { t in
                    let ai = t.showsAsRemote ? nil : t.ai
                    return SavedTab(title: t.customTitle, directory: t.directory, ssh: ai == nil ? t.ssh : nil, ai: ai)
                },
                              selected: g.tabs.firstIndex { $0 === g.selected } ?? 0)
            case .split(let s):
                return .split(vertical: s.vertical, ratio: Double(s.ratio), first: node(s.first), second: node(s.second))
            }
        }
        return SavedWorkspace(name: name, directory: workingDirectory, root: node(root),
                              focusedGroup: groups.firstIndex { $0 === focusedGroup } ?? 0, color: color)
    }

    /// Brings a saved arrangement back. A terminal that can't start is left out, and a split
    /// with nothing on one side collapses, so a partly failed restore still gives a usable layout.
    // ponytail: every restored terminal starts its shell at launch, hidden workspaces too.
    // Start those on first show if launching with many saved tabs gets slow.
    private func restore(_ saved: SavedWorkspace) {
        name = saved.name
        color = saved.color
        var savedGroups: [PaneGroup?] = [] // in saved order; nil where no terminal could start
        func build(_ node: SavedNode) -> SplitNode? {
            switch node {
            case .group(let tabs, let selected):
                let g = PaneGroup()
                let made: [Tab?] = tabs.map { s in
                    guard let tab = makeTab(directory: s.directory) else { return nil }
                    tab.customTitle = s.title
                    tab.directory = s.directory
                    // A remote tab comes back as a shell with its ssh command typed, not run:
                    // connecting again is the user's Return.
                    if let host = s.ssh, SSH.isValid(host) {
                        tab.ssh = host
                        typeAtFirstPrompt((SSH.command(for: host), false), in: tab, host: host)
                    } else if s.ssh == nil, let ai = s.ai,
                              let line = AIResume.line(for: ai, tabFolder: s.directory ?? workingDirectory, claude: AIResume.claude, codex: AIResume.codex,
                                                       exists: { var folder: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &folder) && folder.boolValue }) {
                        // A tab that ran Claude Code or Codex comes back with the command that
                        // resumes that session typed, never run: going back into it is the user's Return.
                        // ponytail: two tabs on one session both get its line (Claude Code interleaves
                        // if both run); dedupe here if that shows up.
                        (tab.ai, tab.aiOffered) = (ai, true)
                        typeAtFirstPrompt((line, false), in: tab)
                    }
                    return tab
                }
                g.tabs = made.compactMap { $0 }
                restoredTabs += g.tabs.count
                savedGroups.append(g.tabs.isEmpty ? nil : g)
                guard !g.tabs.isEmpty else { return nil }
                g.selectedID = (restoredItem(made, at: selected) ?? g.tabs[0]).id
                return .group(g)
            case .split(let vertical, let ratio, let first, let second):
                guard let a = build(first) else { return build(second) }
                guard let b = build(second) else { return a }
                return .split(Split(vertical: vertical, ratio: min(max(CGFloat(ratio), 0.05), 0.95), first: a, second: b))
            }
        }
        guard let tree = build(saved.root) else { return }
        root = tree
        focusedGroup = restoredItem(savedGroups, at: saved.focusedGroup) ?? groups[0]
        rebuild()
    }

    var groups: [PaneGroup] { root.groups }
    func group(of tab: Tab) -> PaneGroup? { groups.first { $0.tabs.contains { $0 === tab } } }
    func view(for group: PaneGroup) -> PaneGroupView? { groupViews[group.id] }
    var focusedTab: Tab? { focusedGroup.selected }

    // MARK: Commands

    /// A new terminal, wired up but not in a group yet. `directory` nil = the workspace's folder.
    /// Returns nil when the terminal can't start, after saying why: in an alert, or only in the log
    /// in a test run and, while the workspace is made, for all but the first failure (for every one
    /// in a workspace made `quiet`; see `startFailures`).
    private func makeTab(directory: String? = nil) -> Tab? {
        let surface: TerminalSurfaceView
        // The id comes first: the terminal is told which tab it is in.
        let id = UUID()
        if let current = Self.beforeNewTerminal() { environment = current }
        do {
            surface = try runtime.makeSurface(workingDirectory: directory ?? workingDirectory, command: shellCommand,
                                              environment: environment.merging(["TERMSPACE_TAB_ID": id.uuidString]) { $1 })
        } catch {
            let saidAlready = (startFailures ?? 0) > 0
            startFailures? += 1
            if headless || saidAlready { NSLog("[Termspace] couldn't open a terminal: %@", "\(error)"); return nil }
            let alert = NSAlert()
            alert.messageText = "Couldn't open a terminal"
            alert.informativeText = "The terminal engine failed to start a session (\(error)). Nothing was run."
            alert.runModal()
            return nil
        }
        let tab = Tab(id: id, surface: surface)
        wire(tab)
        return tab
    }

    @discardableResult
    func addTab(to group: PaneGroup? = nil) -> Tab? {
        let group = group ?? focusedGroup
        guard let tab = makeTab() else { return nil }
        group.tabs.append(tab)
        group.selectedID = tab.id
        rebuild()
        focus(tab)
        return tab
    }

    /// Opens a remote tab and connects. Returns nil when `destination` is not a plain host name
    /// or the terminal can't start.
    @discardableResult
    func addSSHTab(_ destination: String, to group: PaneGroup? = nil) -> Tab? {
        guard SSH.isValid(destination), let tab = addTab(to: group) else { return nil }
        tab.ssh = destination
        typeAtFirstPrompt((SSH.command(for: destination), true), in: tab, host: destination)
        if let g = self.group(of: tab) { view(for: g)?.refresh() }
        onLayoutChange?()
        return tab
    }

    /// How long a remote tab waits for its shell's first prompt.
    static var promptWait: Duration = .seconds(10)
    /// Run before every new terminal starts: the environment it gets (telemetry's variables can
    /// change just then, also for a workspace still being made), or nil to keep the workspace's own.
    static var beforeNewTerminal: () -> [String: String]? = { nil }

    /// Arms `input` for `tab`'s first prompt. If none is reported in time (a shell without
    /// integration, or startup files that are still busy), nothing is typed, ever: a late report
    /// must not type an old command into whatever runs by then. A tab the user just asked to
    /// connect to `host` then becomes a plain local tab and a note says so. A restored one keeps
    /// its host in the saved layout, so a slow launch does not cost it its remote tabs, but for
    /// this session it stops showing the host's name and icon: it is a local shell. Without a
    /// host (an AI session's resume line) the session stays saved for the next launch (`aiNotTyped`).
    func typeAtFirstPrompt(_ input: (text: String, run: Bool), in tab: Tab, host: String? = nil) {
        tab.pendingInput = input
        let wait = Self.promptWait
        Task { @MainActor [weak self, weak tab] in
            try? await Task.sleep(for: wait)
            guard let self, let tab, tab.pendingInput != nil else { return }
            tab.pendingInput = nil
            guard let host else { tab.aiNotTyped = tab.ai != nil; return }
            if input.run { tab.ssh = nil } else { tab.sshNotTyped = true }
            if let g = self.group(of: tab) { self.view(for: g)?.refresh() }
            self.onStatusChange?() // the status bar named the host
            guard input.run else { return }
            self.onLayoutChange?()
            self.onNotification?(tab, "Not connected to \(host)", "This shell showed no prompt Termspace can see. Run ssh there yourself.")
        }
    }

    /// Types `tab.pendingInput` into its shell. Called when the shell reports its folder, which
    /// shell integration does at each prompt: the one sign that a shell, and not a program its
    /// startup files run, is reading. Without that sign nothing is typed (a guess after a few
    /// seconds could land in a startup question or in a tmux session it attached to).
    private static func flushPendingInput(_ tab: Tab) {
        guard let input = tab.pendingInput else { return }
        tab.pendingInput = nil
        tab.surface.type(input.text, run: input.run)
    }

    /// Gives a tab a name of the user's. An empty name goes back to the terminal's own title.
    func rename(_ tab: Tab, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        tab.customTitle = name.isEmpty ? nil : name
        if let g = group(of: tab) { view(for: g)?.refresh() }
        onLayoutChange?()
    }

    /// Splits the focused group; the new group gets a fresh terminal.
    @discardableResult
    func split(vertical: Bool) -> PaneGroup? {
        zoomedGroup = nil // the arrangement changes: back to showing all of it
        let target = focusedGroup
        let new = PaneGroup()
        root = root.replacing(target, with: .split(Split(vertical: vertical, first: .group(target), second: .group(new))))
        guard addTab(to: new) != nil else {
            if let r = root.removing(new) { root = r }
            rebuild()
            if let t = focusedGroup.selected { focus(t) }
            return nil
        }
        return new
    }

    /// Moves `tab` into `group` at `index` (end if nil). The live surface is re-hosted, not recreated.
    func move(_ tab: Tab, to group: PaneGroup, at index: Int? = nil) {
        guard let source = self.group(of: tab) else { return }
        if source !== group { zoomedGroup = nil }
        var insertAt = index ?? group.tabs.count
        if source === group, let from = source.tabs.firstIndex(where: { $0 === tab }), from < insertAt { insertAt -= 1 }
        source.tabs.removeAll { $0 === tab }
        group.tabs.insert(tab, at: min(max(insertAt, 0), group.tabs.count))
        group.selectedID = tab.id
        if source !== group {
            if source.tabs.isEmpty { removeGroup(source) } else if source.selectedID == tab.id { source.selectedID = source.tabs.first?.id }
        }
        rebuild()
        focus(tab)
    }

    /// Shows the focused pane alone, or brings the others back. With one pane there is nothing to zoom.
    func toggleZoom() {
        zoomedGroup = zoomedGroup == nil && groups.count > 1 ? focusedGroup : nil
        rebuild()
        if let tab = focusedGroup.selected { focus(tab) }
    }

    /// Asks for the branches this workspace shows to be read again (in the background, see
    /// `GitBranches`): its own folder's for the sidebar, and for each pane's chip that of the
    /// folder its tab in front is in.
    func reloadBranches() {
        GitBranches.shared.reload(workingDirectory ?? NSHomeDirectory())
        for directory in groups.compactMap({ $0.selected?.directory }) { GitBranches.shared.reload(directory) }
    }

    /// Whether this group's terminals are on screen (its workspace is, and no other pane is zoomed over it).
    func shows(_ group: PaneGroup) -> Bool { isShown && (zoomedGroup == nil || zoomedGroup === group) }

    /// Whether dropping `tab` on `target` in `zone` would change anything. A tab already in that
    /// group has nowhere to go in its middle, and a group's only tab can't split its own pane.
    func canDrop(_ tab: Tab, on target: PaneGroup, _ zone: DropZone) -> Bool {
        guard let source = group(of: tab) else { return false }
        return source !== target || (zone != .center && source.tabs.count > 1)
    }

    /// A tab dropped on a pane: the middle joins that pane's tabs, an edge splits the pane and
    /// puts the tab in a new group on that side. The live terminal is re-hosted, not restarted.
    @discardableResult
    func drop(_ tab: Tab, on target: PaneGroup, _ zone: DropZone) -> Bool {
        guard canDrop(tab, on: target, zone) else { return false }
        if zone == .center { move(tab, to: target); return true }
        let new = PaneGroup()
        // A stacked split has its first side on top (see SplitContainer).
        let newFirst = zone == .left || zone == .top
        root = root.replacing(target, with: .split(Split(vertical: zone == .left || zone == .right,
                                                         first: .group(newFirst ? new : target), second: .group(newFirst ? target : new))))
        move(tab, to: new)
        return true
    }

    func moveFocusedTab(toNext forward: Bool) {
        guard let tab = focusedTab, let i = groups.firstIndex(where: { $0 === focusedGroup }) else { return }
        let all = groups
        let j = i + (forward ? 1 : -1)
        if all.indices.contains(j) {
            move(tab, to: all[j])
        } else if focusedGroup.tabs.count > 1 {
            // VS Code behaviour: moving past the last group creates a new group beside it.
            let source = focusedGroup
            let new = PaneGroup()
            let s = Split(vertical: true, first: forward ? .group(source) : .group(new), second: forward ? .group(new) : .group(source))
            root = root.replacing(source, with: .split(s))
            move(tab, to: new)
        }
    }

    func selectTab(_ tab: Tab) {
        guard let g = group(of: tab) else { return }
        g.selectedID = tab.id
        view(for: g)?.refresh()
        focus(tab)
        onLayoutChange?()
    }

    func selectAdjacentTab(_ delta: Int) {
        let g = focusedGroup
        guard let cur = g.selected, let i = g.tabs.firstIndex(where: { $0 === cur }), !g.tabs.isEmpty else { return }
        selectTab(g.tabs[(i + delta + g.tabs.count) % g.tabs.count])
    }

    /// Closes a tab. Asks first when a process other than an idle shell is running, unless `force`.
    func close(_ tab: Tab, force: Bool = false) {
        guard !force, tab.surface.needsConfirmClose, let window = rootView.window else { finishClose(tab); return }
        let alert = NSAlert()
        alert.messageText = "Close “\(tab.displayTitle)”?"
        alert.informativeText = "A process is still running in this terminal. Closing it will end the process."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] r in
            if r == .alertFirstButtonReturn { self?.finishClose(tab) }
        }
    }

    /// Closes the pane that has the keyboard, with every tab in it. Asks once when something is
    /// still running there.
    func closeFocusedGroup() {
        let tabs = focusedGroup.tabs
        let busy = tabs.filter(\.surface.needsConfirmClose).count
        // A tab that closed while the question was up is no longer in a group, and is skipped.
        let closeAll = { [weak self] in tabs.forEach { self?.close($0, force: true) } }
        guard busy > 0, let window = rootView.window else { closeAll(); return }
        let alert = NSAlert()
        alert.messageText = "Close this pane?"
        alert.informativeText = busy == 1 ? "A process is still running in one of its terminals. Closing the pane will end it."
            : "Processes are still running in \(busy) of its terminals. Closing the pane will end them."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { r in
            if r == .alertFirstButtonReturn { closeAll() }
        }
    }

    /// Ends every terminal here without asking; `onEmpty` fires after the last one.
    func closeAll() {
        for tab in groups.flatMap(\.tabs) { close(tab, force: true) }
    }

    private func finishClose(_ tab: Tab) {
        guard let g = group(of: tab) else { return }
        setAttention(.none, on: tab) // its mark on the workspace row and its toast go with it
        setProgress(.none, on: tab)
        onTabClosed?(tab)
        g.tabs.removeAll { $0 === tab }
        tab.surface.removeFromSuperview()
        tab.surface.close()
        if g.tabs.isEmpty {
            if groups.count == 1 { onEmpty?(); return }
            removeGroup(g)
        } else if g.selectedID == tab.id {
            g.selectedID = g.tabs.last?.id
        }
        rebuild()
        if let t = (groups.contains { $0 === focusedGroup } ? focusedGroup : groups.first)?.selected { focus(t) }
    }

    func moveFocus(_ dir: Direction) {
        if zoomedGroup != nil { zoomedGroup = nil; rebuild() } // the other panes have to be there to move to
        guard let from = view(for: focusedGroup), let window = rootView.window else { return }
        let a = from.convert(from.bounds, to: nil)
        let candidates = groups.compactMap { g -> (PaneGroup, CGFloat)? in
            guard g !== focusedGroup, let v = view(for: g) else { return nil }
            let b = v.convert(v.bounds, to: nil)
            let ok = switch dir {
            case .left: b.maxX <= a.minX + 1
            case .right: b.minX >= a.maxX - 1
            case .up: b.minY >= a.maxY - 1
            case .down: b.maxY <= a.minY + 1
            }
            guard ok else { return nil }
            return (g, hypot(b.midX - a.midX, b.midY - a.midY))
        }
        _ = window
        if let target = candidates.min(by: { $0.1 < $1.1 })?.0, let t = target.selected { focus(t) }
    }

    /// Gives the keyboard to the next pane (`delta` 1) or the one before (-1), in the order the
    /// panes lie left to right and top to bottom. Wraps at both ends.
    func focusAdjacentGroup(_ delta: Int) {
        let all = groups
        guard all.count > 1, let i = all.firstIndex(where: { $0 === focusedGroup }),
              let tab = all[(i + delta + all.count) % all.count].selected else { return }
        focus(tab) // also ends a zoom that hides that pane
    }

    func focus(_ tab: Tab) {
        if let g = group(of: tab) {
            // Going to a tab in a pane that a zoom hides (from a toast, the palette, a click on
            // a notification) ends the zoom first: the keyboard never goes where nobody can see.
            if zoomedGroup != nil, zoomedGroup !== g { zoomedGroup = nil; rebuild() }
            focusedGroup = g
        }
        updateFocusChrome()
        // A hidden workspace only remembers where its focus is (a tab opening, moving or closing
        // in it must not take the keyboard from the workspace on screen).
        guard isShown else { return }
        // A surface that left the responder chain without resigning would still think it has
        // focus (Ghostty's host does the same sweep); then hand keyboard focus to the new one.
        for other in groups.flatMap(\.tabs) where other !== tab { _ = other.surface.resignFirstResponder() }
        tab.surface.window?.makeFirstResponder(tab.surface)
    }

    /// The user is looking at this tab: it is the selected tab of the focused group of the
    /// workspace on screen, the window is in sight (not minimised, not fully covered) and is the
    /// one in front, and the app is in front. Test runs stay behind other windows on purpose and
    /// count as in sight and in front, the same way the terminals' own rendering and focus do.
    func isWatching(_ tab: Tab) -> Bool {
        guard isShown, focusedTab === tab, let window = rootView.window, Self.isFrontWindow(window) else { return false }
        let inSight = TerminalSurfaceView.ignoreWindowOcclusion || Self.windowInSight(window)
        return inSight && (NSApp.isActive || TerminalSurfaceView.assumeAppActive)
    }

    /// Whether a window is the one the user is in. Not the key window: a sheet, the palette or
    /// Settings can be key while its terminal window is the one in front. The app sets it.
    static var isFrontWindow: (NSWindow) -> Bool = { _ in true }

    /// Whether a window can be seen at all. A variable so the self-test can say "no" without
    /// taking the real window off the screen (which would also quit the app: it is the last one).
    static var windowInSight: (NSWindow) -> Bool = { !$0.isMiniaturized && $0.occlusionState.contains(.visible) }

    /// The window came back into sight: what is now being looked at loses its mark. (Focus
    /// itself did not change, so nothing else would notice.)
    func lookedAt() { updateFocusChrome() }

    private func setProgress(_ state: TerminalProgress, on tab: Tab) {
        guard tab.progress != state else { return } // programs repeat their state many times a second
        let wasWorking = tab.isWorking
        tab.progress = state
        guard tab.isWorking != wasWorking else { return }
        if let g = group(of: tab) { view(for: g)?.refresh() }
        onActivityChange?(tab)
    }

    private func setAttention(_ mark: Attention, on tab: Tab) {
        guard tab.attention != mark else { return } // a flood of bells is one change, not thousands
        tab.attention = mark
        if let g = group(of: tab) { view(for: g)?.refresh() }
        onAttentionChange?(tab)
    }

    // MARK: Internals

    private func removeGroup(_ g: PaneGroup) {
        if zoomedGroup === g { zoomedGroup = nil } // another pane going away leaves the zoom alone
        if let r = root.removing(g) { root = r }
        groupViews[g.id] = nil
        if focusedGroup === g, let first = groups.first { focusedGroup = first }
    }

    /// Tabs whose title changed since their pane groups were last drawn. A program that sets its
    /// title thousands of times a second costs one redraw per run-loop turn, not one per title:
    /// one per title kept the main thread inside a single terminal tick for 15 s and more.
    private var retitled: [Tab] = []

    private func redrawTitle(of tab: Tab) {
        guard !retitled.contains(where: { $0 === tab }) else { return }
        retitled.append(tab)
        guard retitled.count == 1 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let tabs = self.retitled
            self.retitled = []
            for g in self.groups where g.tabs.contains(where: { t in tabs.contains { $0 === t } }) { self.view(for: g)?.refresh() }
        }
    }

    private func wire(_ tab: Tab) {
        tab.surface.onFocusChange = { [weak self, weak tab] focused in
            guard focused, let self, let tab, let g = self.group(of: tab) else { return }
            self.focusedGroup = g
            self.updateFocusChrome()
        }
        tab.surface.onEvent = { [weak self, weak tab] event in
            guard let self, let tab else { return }
            switch event {
            case .title(let t):
                // A status frame from a remote machine is data for this tab, never its title, and
                // checked first so that it cannot move the ssh title phase either.
                if let frame = ClaudeStatus.frame(title: t) {
                    switch frame {
                    case .status(let status): (tab.remoteStatus, tab.remoteStatusAt) = (status, Date())
                    case .clear: Self.clearRemoteStatus(tab)
                    case .ignored: return
                    }
                    self.onStatusChange?()
                    return
                }
                if tab.ssh != nil {
                    let ours = t.contains("ssh -- ")
                    if ours, tab.sshTitlePhase == 0 { tab.sshTitlePhase = 1 } else if !ours, tab.sshTitlePhase == 1 { tab.sshTitlePhase = 2 }
                }
                tab.title = t.isEmpty ? "Terminal" : t
                tab.titleChanges += 1
                self.redrawTitle(of: tab)
            case .pwd(let path):
                tab.directory = path.isEmpty ? nil : path // empty = the shell no longer says
                // A prompt: the folder may be new, or a command may have switched a branch, and
                // panes often share a repository. So every branch this workspace shows is read again.
                // ponytail: another workspace on the same repository keeps the old branch until
                // it is shown, has a prompt of its own, or the app comes back to the front.
                self.reloadBranches()
                if let g = self.group(of: tab) { self.view(for: g)?.refresh() }
                // The shell is back at a prompt, so whatever reported work is over, also when it
                // was interrupted or crashed before it could say so.
                self.setProgress(.none, on: tab)
                Self.clearRemoteStatus(tab)
                Self.flushPendingInput(tab)
                self.onLayoutChange?()
                self.onStatusChange?()
            case .bell:
                tab.bellCount += 1
                // `max`: a bell never hides a notification that is still unread.
                if !self.isWatching(tab) { self.setAttention(max(tab.attention, .bell), on: tab) }
            case .notification(let title, let body):
                // Nothing to say, or the user is already looking at this terminal.
                guard !(title.isEmpty && body.isEmpty), !self.isWatching(tab) else { break }
                self.setAttention(.notification, on: tab)
                self.onNotification?(tab, title, body)
            case .progress(let state, _):
                self.setProgress(state, on: tab)
            case .commandFinished:
                // The same as at a prompt above, for shells that report their folder only when
                // it changes (bash, fish): the command may have switched a branch, and whatever
                // reported work is over.
                self.reloadBranches()
                self.setProgress(.none, on: tab)
                Self.clearRemoteStatus(tab)
                // The AI session that ran here has ended (or was put in the background with
                // Ctrl+Z), or the resume line offered was run or thrown away: it is not kept.
                // Not while that line waits to be typed: fish reports a finished command at its
                // first prompt already.
                if tab.ai != nil, tab.pendingInput == nil, !tab.aiNotTyped {
                    (tab.ai, tab.aiOffered) = (nil, false)
                    self.onLayoutChange?()
                }
                self.onCommandFinished?(tab)
            case .childExited:
                self.setProgress(.none, on: tab) // whatever was working is gone
                if tab.remoteStatus != nil { Self.clearRemoteStatus(tab); self.onStatusChange?() }
            case .closeRequested(let alive):
                self.close(tab, force: !alive)
            default:
                break
            }
        }
    }

    /// A remote status lasts as long as the command that carried it (ssh, or a Claude Code it ran):
    /// the shell back at a prompt, a command ended or the shell gone means it has ended. A remote
    /// Claude Code killed inside a running ssh sends no end of its own, and none of these come
    /// while ssh runs: `SessionPresentation.make` calls its figures stale after `remoteStaleAfter`
    /// during a turn, `remoteIdleStaleAfter` otherwise.
    private static func clearRemoteStatus(_ tab: Tab) { (tab.remoteStatus, tab.remoteStatusAt) = (nil, nil) }

    /// Re-hosts views from the model. Group views are reused; split containers are rebuilt.
    func rebuild() {
        let live = Set(groups.map(\.id))
        groupViews = groupViews.filter { live.contains($0.key) }
        // Build the new tree inside the window: each new split container is attached first, then
        // its children move into it. A staying group view so moves window→window and never leaves
        // the window (leaving would flicker the terminal and reset the first responder).
        let stale = rootView.subviews
        let content = build(root, in: rootView)
        // Terminals move to their new group views first, while their old place is still in the
        // window: a tab leaving a group that is about to go would otherwise drop out of the
        // window for a moment (a flicker, and the keyboard would have to be handed back).
        groups.forEach { view(for: $0)?.refresh() }
        // Only old containers still hanging off rootView; views that moved into the new tree are kept.
        stale.filter { $0 !== content && $0.superview === rootView }.forEach { $0.removeFromSuperview() }
        // Zoomed: that group's view comes out of its split and fills the workspace. The rest of
        // the tree is hidden, not removed, so its terminals stay in the window.
        if let zoomed = zoomedGroup, groups.count > 1, let view = groupViews[zoomed.id] {
            content.isHidden = true
            view.frame = rootView.bounds
            view.autoresizingMask = [.width, .height]
            rootView.addSubview(view)
        } else {
            zoomedGroup = nil
        }
        updateFocusChrome()
        onLayoutChange?()
    }

    /// Puts the view for `node` into `parent` (rootView or a split container) and returns it.
    private func build(_ node: SplitNode, in parent: NSView) -> NSView {
        let view: NSView
        switch node {
        case .group(let g):
            view = groupViews[g.id] ?? PaneGroupView(group: g, controller: self)
            groupViews[g.id] = view as? PaneGroupView
        case .split(let s):
            let container = SplitContainer(split: s, frame: parent === rootView ? rootView.bounds : NSRect(x: 0, y: 0, width: 400, height: 300))
            container.onRatioChange = { [weak self] in self?.onLayoutChange?() } // a drag's many calls are one save (scheduleSave)
            view = container
        }
        if parent === rootView {
            view.frame = rootView.bounds
            view.autoresizingMask = [.width, .height]
            if view.superview !== rootView { rootView.addSubview(view) }
        } else if let container = parent as? NSSplitView {
            container.addArrangedSubview(view)
        }
        if case .split(let s) = node {
            _ = build(s.first, in: view)
            _ = build(s.second, in: view)
            // Lay out by the stored ratio (adjustSubviews would split evenly and overwrite it).
            view.resizeSubviews(withOldSize: view.bounds.size)
        }
        return view
    }

    private func updateFocusChrome() {
        for g in groups { view(for: g)?.isFocusedGroup = g === focusedGroup }
        // Every way of coming to look at a tab ends up here (a click, a shortcut, a workspace
        // switch, the app coming to the front), so this is the one place a mark is cleared.
        if let tab = focusedTab, isWatching(tab) { setAttention(.none, on: tab) }
        onStatusChange?()
    }
}
