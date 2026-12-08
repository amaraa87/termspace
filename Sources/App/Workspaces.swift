import AppKit
import TerminalAdapter

/// A named run of neighbouring workspaces in one window's sidebar, with a colour its workspaces
/// take when they have none of their own, and a fold. It is held by its workspaces, so it is there
/// only while one of them is.
// ponytail: a group ends with its last workspace, so its name and colour go too. Keep empty groups
// (a store list, a saved array) if someone wants a group to wait for workspaces.
@MainActor
final class WorkspaceGroup {
    /// New at every launch, like a workspace's; names the group's header row.
    let id = UUID()
    var name: String
    var color: WorkspaceColor?
    /// Folded: the sidebar shows its header and, of its workspaces, only the one on screen.
    var collapsed: Bool
    init(name: String, color: WorkspaceColor? = nil, collapsed: Bool = false) {
        self.name = name
        self.color = color
        self.collapsed = collapsed
    }
}

/// The window's workspaces. Each one is a `WorkspaceController` (its own split tree and
/// terminals) and exactly one is shown. The others stay in the window, hidden, so their terminals
/// never leave it; they stop rendering and can't take the keyboard, and their shells keep running.
/// One moved to another window (`detach`) goes straight from this window to that one.
@MainActor
final class WorkspaceStore {
    /// Holds every workspace's root view; only the current one is unhidden.
    let container = NSView()
    private(set) var all: [WorkspaceController] = []
    private(set) var current: WorkspaceController
    /// How many terminals of the arrangement this window was made with started: the saved one, or
    /// for New Window its one workspace in the copied default layout (fresh ones opened in their
    /// place don't count). The app reads it at launch only.
    let restoredTabs: Int
    /// The list, a name, a colour, a group or the selection changed (the sidebar and the menu redraw from this).
    var onChange: (() -> Void)?
    /// The last workspace closed.
    var onEmpty: (() -> Void)?
    /// Something worth saving changed, here or inside a workspace.
    var onLayoutChange: (() -> Void)?
    /// A tab started or stopped reporting work, in any workspace. Nothing to save.
    var onActivityChange: ((Tab) -> Void)?
    /// A tab closed for good, in any workspace.
    var onTabClosed: ((Tab) -> Void)?
    /// A command that ran in a tab's shell has ended, in any workspace.
    var onCommandFinished: ((Tab) -> Void)?
    /// What the status bar says may be different now (see `WorkspaceController.onStatusChange`).
    var onStatusChange: (() -> Void)?
    /// A tab's attention mark changed, in any workspace. Nothing to save.
    var onAttentionChange: ((Tab) -> Void)?
    /// A tab the user is not looking at sent a desktop notification: (tab, title, body).
    var onNotification: ((Tab, String, String) -> Void)?
    /// The layout new workspaces in this window open in (`TerminalWindow.newWorkspace`); nil = none
    /// set. Saved with the window, and a new window made from this one starts with a copy.
    var newWorkspaceLayout: PaneLayout? { didSet { if newWorkspaceLayout != oldValue { changed() } } }

    private let runtime: TerminalRuntime
    private let shellCommand: String?
    /// What every terminal opened from now on gets (the app turns telemetry's variables on and off
    /// here). Terminals already open keep what they started with.
    var environment: [String: String] { didSet { all.forEach { $0.environment = environment } } }
    private let headless: Bool
    private static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// `window` = this window as the last run saved it, or for New Window one workspace in the
    /// default layout it copies (`AppDelegate.newWindow`). Its workspaces come back with fresh
    /// shells; one whose terminals can't start is left out. Without it: one workspace, one tab.
    init(runtime: TerminalRuntime, shellCommand: String?, environment: [String: String], headless: Bool,
         window layout: SavedWindow? = nil) {
        self.runtime = runtime
        self.shellCommand = shellCommand
        self.environment = environment
        self.headless = headless
        newWorkspaceLayout = layout?.newWorkspaceLayout
        let made: [WorkspaceController?] = (layout?.workspaces ?? []).map {
            let ws = WorkspaceController(runtime: runtime, workingDirectory: $0.directory ?? Self.home, shellCommand: shellCommand,
                                         environment: environment, headless: headless, layout: $0)
            return ws.focusedTab == nil ? nil : ws
        }
        // A sidebar group is a run of neighbouring saved workspaces with the same group id; the
        // first one's name, colour and fold are the group's. Cut on the saved entries, so one that
        // could not start does not join or split its neighbours.
        let saved = layout?.workspaces ?? []
        for run in SidebarOrder.runs(saved.map { $0.sidebarGroup?.id }) {
            guard let first = saved[run.lowerBound].sidebarGroup else { continue }
            let group = WorkspaceGroup(name: first.name, color: first.color, collapsed: first.collapsed == true)
            for i in run { made[i]?.sidebarGroup = group }
        }
        let restored = made.compactMap { $0 }
        restoredTabs = restored.reduce(0) { $0 + $1.restoredTabs }
        if restored.isEmpty {
            // Each workspace that was left out has said why its terminals can't start; the one made
            // in their place does not say it again (⇧⌘N with a default layout: one alert, not two).
            current = WorkspaceController(runtime: runtime, workingDirectory: Self.home, shellCommand: shellCommand,
                                          environment: environment, headless: headless, quiet: !made.isEmpty)
            current.name = "Workspace 1"
            adopt(current)
        } else {
            current = restoredItem(made, at: layout?.current ?? 0) ?? restored[0]
            restored.forEach(adopt)
        }
    }

    /// A new window's workspaces when it is made for one that left another window (`detach`):
    /// that one alone, as it is. Nothing of its own is made and no shell starts. It joins with
    /// `attach`, once the container is in the new window.
    init(runtime: TerminalRuntime, shellCommand: String?, environment: [String: String], headless: Bool,
         adopting ws: WorkspaceController) {
        self.runtime = runtime
        self.shellCommand = shellCommand
        self.environment = environment
        self.headless = headless
        restoredTabs = 0
        current = ws
    }

    /// Takes in a workspace that left another window (`detach`) and shows it. Only once the
    /// container is in its window: a view put in a container outside any window leaves its old
    /// window on the way, and its terminals count that as a detach.
    func attach(_ ws: WorkspaceController) {
        adopt(ws)
        select(ws) // `detach` hid it
    }

    /// This window's workspaces to keep for the next launch (its frame is the window's to add).
    /// Each workspace of a sidebar group carries the group, numbered from 0 in list order; an open
    /// group writes no fold.
    var saved: SavedWindow {
        let numbers = SidebarOrder.numbered(all.map { $0.sidebarGroup?.id })
        let workspaces = zip(all, numbers).map { ws, number in
            var saved = ws.saved
            if let group = ws.sidebarGroup, let number {
                saved.sidebarGroup = SavedSidebarGroup(id: number, name: group.name, color: group.color, collapsed: group.collapsed ? true : nil)
            }
            return saved
        }
        return SavedWindow(frame: nil, workspaces: workspaces, current: all.firstIndex { $0 === current } ?? 0, newWorkspaceLayout: newWorkspaceLayout)
    }

    /// This window's sidebar groups, in the list's order.
    var sidebarGroups: [WorkspaceGroup] {
        var seen = Set<UUID>()
        return all.compactMap(\.sidebarGroup).filter { seen.insert($0.id).inserted }
    }

    /// Opens a workspace in `layout` and shows it: a fresh shell in each pane, the first pane with
    /// the keyboard. `directory` nil = home; otherwise its terminals start there and it is named
    /// after the folder. Returns nil when none of its terminals can start.
    @discardableResult
    func add(directory: String? = nil, layout: PaneLayout = .pane) -> WorkspaceController? {
        // Through the restore path, one pane too: it sets the ratios and the focused pane, and a
        // side whose terminal can't start collapses.
        // ponytail: no minimum pane size when a layout opens (as Split Right); refuse or drop to
        // fewer panes if a Grid in a narrow window turns out unusable.
        let ws = WorkspaceController(runtime: runtime, workingDirectory: directory ?? Self.home, shellCommand: shellCommand,
                                     environment: environment, headless: headless, layout: SavedWorkspace(name: "", root: layout.root))
        guard ws.focusedTab != nil else { return nil } // the controller already said why
        if let directory {
            ws.name = FileManager.default.displayName(atPath: directory)
        } else {
            // The lowest number not in use (names can come from a saved layout or from the user).
            let n = (1...).first { n in !all.contains { $0.name == "Workspace \(n)" } } ?? all.count + 1
            ws.name = "Workspace \(n)"
        }
        adopt(ws)
        select(ws)
        return ws
    }

    func select(_ ws: WorkspaceController) {
        guard all.contains(where: { $0 === ws }) else { return }
        let old = current
        current = ws
        // Order matters: show the new one and hand it the keyboard while the old terminal can
        // still resign normally, then hide the old one.
        ws.isShown = true
        if let tab = ws.focusedTab { ws.focus(tab) }
        if old !== ws { old.isShown = false }
        changed()
    }

    /// Goes to a tab wherever it is: shows its workspace, selects it and gives it the keyboard.
    /// A tab that has closed since is not found, and nothing happens.
    func goToTab(_ id: UUID) {
        for ws in all {
            guard let tab = ws.groups.flatMap(\.tabs).first(where: { $0.id == id }) else { continue }
            ws.selectTab(tab) // in a hidden workspace this only remembers the tab
            if ws !== current { select(ws) }
            return
        }
    }

    func select(index: Int) {
        if all.indices.contains(index) { select(all[index]) }
    }

    /// Shows the next workspace in the list (`delta` 1) or the one before (-1). Wraps at both ends.
    func selectAdjacent(_ delta: Int) {
        guard all.count > 1, let i = all.firstIndex(where: { $0 === current }) else { return }
        select(all[(i + delta + all.count) % all.count])
    }

    func rename(_ ws: WorkspaceController, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ws.name else { return }
        ws.name = name
        changed()
    }

    /// A workspace's own colour in the sidebar (nil = its group's, or none).
    func setColor(_ color: WorkspaceColor?, of ws: WorkspaceController) {
        guard color != ws.color else { return }
        ws.color = color
        changed()
    }

    /// A sidebar group's colour: what its workspaces without a colour of their own show.
    func setColor(_ color: WorkspaceColor?, of group: WorkspaceGroup) {
        guard color != group.color else { return }
        group.color = color
        changed()
    }

    /// As a workspace's: trimmed, and an empty or unchanged name changes nothing.
    func rename(_ group: WorkspaceGroup, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != group.name else { return }
        group.name = name
        changed()
    }

    /// Folds or unfolds a sidebar group. Only its rows go or come back: the selection, the order
    /// and every number stay as they are.
    func setCollapsed(_ collapsed: Bool, of group: WorkspaceGroup) {
        guard collapsed != group.collapsed else { return }
        group.collapsed = collapsed
        changed()
    }

    /// The group goes; its workspaces stay where they are, in no group. Nothing closes.
    func ungroup(_ group: WorkspaceGroup) {
        let members = all.filter { $0.sidebarGroup === group }
        guard !members.isEmpty else { return }
        members.forEach { $0.sidebarGroup = nil }
        changed()
    }

    /// One change of place or group in the list, by the pure rule (`SidebarOrder.apply`), which
    /// keeps a group's workspaces neighbours; nothing when it would change nothing. A group it
    /// makes is named "Group N", the lowest N no group of this window has, and is returned. Only
    /// `all` is reordered: no view moves (only the workspace on screen is unhidden, so their order
    /// is never seen). A folded group that a workspace not on screen joins (a drop, Group with)
    /// opens: `SidebarOrder.rows` would give that workspace no row. One that moves whole stays folded.
    @discardableResult
    func move(_ ws: WorkspaceController, _ move: SidebarOrder.Move<UUID>) -> WorkspaceGroup? {
        guard let index = all.firstIndex(where: { $0 === ws }) else { return nil }
        let groups = sidebarGroups, names = Set(groups.map(\.name))
        let made = WorkspaceGroup(name: "Group \((1...).first { !names.contains("Group \($0)") } ?? groups.count + 1)")
        let keys = all.map { $0.sidebarGroup?.id }
        let result = SidebarOrder.apply(move, to: index, in: keys, new: made.id)
        guard result.order != Array(all.indices) || result.groups != keys else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: (groups + [made]).map { ($0.id, $0) })
        let groupBefore = ws.sidebarGroup
        all = result.order.map { all[$0] }
        for (member, key) in zip(all, result.groups) { member.sidebarGroup = key.flatMap { byID[$0] } }
        if let g = ws.sidebarGroup, g !== groupBefore, g.collapsed, ws !== current { g.collapsed = false }
        changed()
        return result.groups.contains(made.id) ? made : nil
    }

    /// Closes a workspace and every terminal in it. Asks first when something is running, unless `force`.
    func close(_ ws: WorkspaceController, force: Bool = false) {
        let busy = ws.groups.flatMap(\.tabs).filter(\.surface.needsConfirmClose).count
        guard !force, busy > 0, let window = container.window else { ws.closeAll(); return }
        let alert = NSAlert()
        alert.messageText = "Close workspace “\(ws.name)”?"
        alert.informativeText = busy == 1 ? "A process is still running in one of its terminals. Closing the workspace will end it."
            : "Processes are still running in \(busy) of its terminals. Closing the workspace will end them."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { r in
            if r == .alertFirstButtonReturn { ws.closeAll() }
        }
    }

    /// Lets `ws` go to another window (Move Workspace to New Window) without closing anything. Its
    /// views stay here, hidden, until the other window's store adopts them: moved by `addSubview`
    /// alone they never leave a window, so their terminals keep running and rendering. Hidden
    /// first, because a view moved that way is never told it lost the keyboard. nil, and nothing
    /// changed, when it is this window's only workspace or not one of its own.
    func detach(_ ws: WorkspaceController) -> WorkspaceController? {
        guard all.count > 1, let i = all.firstIndex(where: { $0 === ws }) else { return nil }
        // A sidebar group is this window's: the workspace leaves it here, with its own colour and no more.
        ws.sidebarGroup = nil
        ws.isShown = false
        all.remove(at: i)
        // Nothing of it reports here any more (the other store sets its own).
        ws.onEmpty = nil
        ws.onLayoutChange = nil
        ws.onAttentionChange = nil
        ws.onActivityChange = nil
        ws.onTabClosed = nil
        ws.onCommandFinished = nil
        ws.onStatusChange = nil
        ws.onNotification = nil
        if current === ws { select(all[min(i, all.count - 1)]) } else { changed() }
        return ws
    }

    // ponytail: a new workspace is always last and in no group (this appends). Put it below the
    // one on screen, in its group, if that is asked for.
    private func adopt(_ ws: WorkspaceController) {
        all.append(ws)
        // Its last tab closed (the user confirmed that, or its shell exited): the workspace goes too.
        ws.onEmpty = { [weak self, weak ws] in
            if let ws { self?.remove(ws) }
        }
        ws.onLayoutChange = { [weak self] in self?.onLayoutChange?() }
        ws.onAttentionChange = { [weak self] tab in self?.onAttentionChange?(tab) }
        ws.onActivityChange = { [weak self] tab in self?.onActivityChange?(tab) }
        ws.onTabClosed = { [weak self] tab in self?.onTabClosed?(tab) }
        ws.onCommandFinished = { [weak self] tab in self?.onCommandFinished?(tab) }
        ws.onStatusChange = { [weak self] in self?.onStatusChange?() }
        ws.onNotification = { [weak self] tab, title, body in self?.onNotification?(tab, title, body) }
        ws.rootView.frame = container.bounds
        ws.rootView.autoresizingMask = [.width, .height]
        if ws !== current { ws.isShown = false } // until select() shows it
        container.addSubview(ws.rootView)
    }

    /// Only ever called for a workspace whose terminals are all closed.
    private func remove(_ ws: WorkspaceController) {
        guard let i = all.firstIndex(where: { $0 === ws }) else { return }
        all.remove(at: i)
        ws.rootView.removeFromSuperview()
        if all.isEmpty { onEmpty?(); return }
        // A closed current workspace hands over to its neighbour; a hidden one just leaves the list.
        if current === ws { select(all[min(i, all.count - 1)]) } else { changed() }
    }

    private func changed() {
        onChange?()
        onLayoutChange?()
    }
}
