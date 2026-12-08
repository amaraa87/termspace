import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SidebarItem: Identifiable, Equatable {
    let id: UUID
    var name: String
    /// Where the workspace's terminals start, with the home folder shortened to "~".
    var path: String
    /// The git branch checked out there (see GitInfo). nil = not a repository, or not known.
    var branch: String?
    /// A terminal in this workspace asked for attention: 0 = no, 1 = it rang the bell,
    /// 2 = it sent a notification.
    var attention: Int = 0
    /// How many of its terminals report that they are at work (see `Tab.isWorking`).
    var working = 0
    /// How many of its terminals sent a notification nobody has looked at: a session stopped to
    /// ask for something.
    var waiting = 0
    /// Its own colour; nil = its group's, or none.
    var color: WorkspaceColor? = nil
    /// The sidebar group it is listed under: the same value on each of the group's workspaces,
    /// which are neighbours.
    var group: SidebarGroup? = nil
    /// The repository when the folder is a linked worktree (a task's), shown after the branch.
    var repo: String? = nil
}

/// A sidebar group as the list draws it (`WorkspaceGroup`).
struct SidebarGroup: Equatable {
    let id: UUID
    var name: String
    var color: WorkspaceColor?
    var collapsed = false
}

/// The workspace list. A plain function of what it is given: the app sets a new value whenever the
/// workspaces change, so there is no second copy of that state here.
struct SidebarView: View {
    var items: [SidebarItem] = []
    var currentID: UUID?
    /// A workspace whose row stays on show in its folded group for a double-click's time after a
    /// click on another row took the selection from it (`SidebarHost.show` sets it).
    var lingering: UUID?
    var select: (UUID) -> Void = { _ in }
    var add: () -> Void = {}
    /// A workspace's id or a group's.
    var rename: (UUID, String) -> Void = { _, _ in }
    var close: (UUID) -> Void = { _ in }
    /// Renaming ended: the keyboard goes back to the terminal.
    var editingEnded: () -> Void = {}
    /// Asks for a name field over this row or group header. The host fills this in
    /// (`SidebarHost.show`); the field is AppKit's, which edits reliably whether or not the window
    /// is the key one.
    var beginRename: (UUID) -> Void = { _ in }
    /// What the menus and a drop ask for, other than a rename or a close. By id: resolved against
    /// the store when it runs.
    var act: (SidebarCommand) -> Void = { _ in }
    /// The pinned tools' commands (Settings › Claude Tools), for the Claude tools above the footer; none = no panel.
    var tools: [String] = []

    @State private var hovered: UUID?
    /// Where a drag over the list would drop: on that row's or header's lower half when `below`; a
    /// nil target is the empty space under the rows.
    @State private var dropMark: (target: UUID?, below: Bool)?

    static let headerHeight: CGFloat = 34
    static let rowHeight: CGFloat = 52
    static let rowSpacing: CGFloat = 6
    static let footerHeight: CGFloat = 34
    static let groupHeaderHeight: CGFloat = 28
    static let toolHeight: CGFloat = 20
    /// The Claude tools' grid shows three and a half rows at most, the half saying it scrolls, so
    /// any number of pins leaves the list its room.
    static let toolsGridMaxHeight: CGFloat = 3 * (toolHeight + 6) + toolHeight / 2
    /// The Claude tools' height for this many pins, two to a row: 10 pt padding, a 14 pt title, a
    /// 6 pt gap, the grid, 10 pt padding. 0 for none (no panel).
    static func toolsPanelHeight(_ count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let rows = CGFloat((count + 1) / 2)
        return 40 + min(rows * toolHeight + (rows - 1) * 6, toolsGridMaxHeight)
    }
    /// How much further right a row in a group starts: its fill, glyph and name move, its right
    /// edge does not.
    static let groupIndent: CGFloat = 14

    /// The rows on show, top to bottom: a header above each group's first workspace, its
    /// workspaces indented under it; of a folded group's workspaces only the one on screen, or the
    /// lingering one (`SidebarOrder.rows`). Read by the self-test.
    var rows: [SidebarOrder.Row] {
        let folded = Set(items.compactMap { $0.group.flatMap { $0.collapsed ? $0.id : nil } })
        return SidebarOrder.rows(items.map { $0.group?.id }, folded: folded, current: items.firstIndex { $0.id == currentID },
                                 lingering: items.firstIndex { $0.id == lingering })
    }
    /// The middle of each of `rows` from the top of the sidebar, in an unscrolled list.
    private static func centers(_ rows: [SidebarOrder.Row]) -> [CGFloat] {
        SidebarOrder.centers(rows, top: headerHeight, row: rowHeight, header: groupHeaderHeight, spacing: rowSpacing)
    }
    /// Where a workspace's row or a group's header is in an unscrolled list: its middle from the top
    /// of the sidebar, where its name starts from the left edge, and whether it is a header. nil
    /// when it is not on show (a workspace hidden in a folded group, or an id that is not here).
    /// What the name field and the self-test's clicks go by.
    func place(of id: UUID) -> (center: CGFloat, nameLeading: CGFloat, header: Bool)? {
        let rows = rows
        for (row, center) in zip(rows, Self.centers(rows)) {
            switch row {
            case .header(let n) where items[n].group?.id == id: return (center, Self.nameLeading, true)
            case .workspace(let n, let indented) where items[n].id == id: return (center, Self.nameLeading + (indented ? Self.groupIndent : 0), false)
            default: continue
            }
        }
        return nil
    }
    /// The name of a workspace or a group in this list; nil for an id that is not here.
    func name(of id: UUID) -> String? {
        items.first { $0.id == id }?.name ?? items.first { $0.group?.id == id }?.group?.name
    }
    /// The middle of the empty space below the last row, from the top, for a sidebar this high; nil
    /// when the rows leave none. For the self-test. The space starts one row gap under the last row
    /// (where a next row would start) and ends at the Claude tools, or at the footer with none.
    func emptyCenter(height: CGFloat) -> CGFloat? {
        let next = Self.centers(rows + [.workspace(items.count, indented: false)]).last ?? 0
        let top = next - Self.rowHeight / 2, bottom = height - Self.footerHeight - Self.toolsPanelHeight(tools.count)
        return bottom > top ? (top + bottom) / 2 : nil
    }

    // The words the sidebar shows and reads out. Plain functions, so the self-test can check them.

    static func countText(_ count: Int) -> String { count == 1 ? "1 workspace" : "\(count) workspaces" }

    /// nil when no workspace is marked: the footer then says nothing at all about attention.
    static func attentionText(_ items: [SidebarItem]) -> String? {
        let count = items.filter { $0.attention > 0 }.count
        return count == 0 ? nil : count == 1 ? "1 needs attention" : "\(count) need attention"
    }

    /// nil when no terminal reports work: the footer then says nothing about it.
    static func workingText(_ items: [SidebarItem]) -> String? {
        let count = items.reduce(0) { $0 + $1.working }
        return count == 0 ? nil : "\(count) working"
    }

    /// What VoiceOver reads for a row: its colour as the dot shows it (its own or its group's), and,
    /// like the row's badge, one state: attention wins over work.
    static func accessibilityLabel(for item: SidebarItem) -> String {
        item.name + (shownColor(of: item).map { ", \($0.title.lowercased())" } ?? "") + ", "
            + (item.branch.map { "branch \($0)" } ?? item.path)
            + (item.repo.map { ", worktree of \($0)" } ?? "")
            + (item.attention > 0 ? ", needs attention" : item.working > 0 ? ", working" : "")
    }

    /// What VoiceOver reads for a group's header: its colour, how many workspaces it has, whether it is folded,
    /// and, as its badge does, the one most pressing state of the workspaces it hides.
    static func accessibilityLabel(forGroup name: String, count: Int, folded: Bool, color: WorkspaceColor?, attention: Int, working: Int) -> String {
        name + (color.map { ", \($0.title.lowercased())" } ?? "") + ", group of \(count)" + (folded ? ", folded" : "")
            + (attention > 0 ? ", needs attention" : working > 0 ? ", working" : "")
    }

    /// The marks of workspaces whose rows are not on show, as one row's: the most pressing
    /// attention, and how many terminals wait and work in all of them.
    static func hiddenMarks(_ hidden: [SidebarItem]) -> (attention: Int, waiting: Int, working: Int) {
        (hidden.map(\.attention).max() ?? 0, hidden.reduce(0) { $0 + $1.waiting }, hidden.reduce(0) { $0 + $1.working })
    }

    /// What a group's header carries: the marks of its workspaces that have no row on show. An open
    /// group hides none, so no mark is drawn twice. The header's badge and its VoiceOver label are
    /// both drawn from this; the self-test reads it.
    func headerMarks(_ group: UUID) -> (attention: Int, waiting: Int, working: Int) {
        let shown = Set(rows.compactMap { row -> Int? in if case .workspace(let n, _) = row { n } else { nil } })
        return Self.hiddenMarks(items.indices.filter { items[$0].group?.id == group && !shown.contains($0) }.map { items[$0] })
    }

    /// The colour a row shows: its own, else its group's.
    static func shownColor(of item: SidebarItem) -> WorkspaceColor? { item.color ?? item.group?.color }

    /// What a dragged workspace row or group header is carried as: a type of the app's own, so it
    /// is dropped in a sidebar and nowhere else (a terminal takes only a tab, and only this app's
    /// builds know the type; another build's drag is told apart by its data: `SidebarDrop.performDrop`).
    /// Declared in Info.plist: undeclared (0.5.1 to 0.6.9), `UTType(identifier)` is nil and
    /// SwiftUI matches no drop target to the drag, so nothing could be dropped.
    static let dragType = UTType(exportedAs: "com.amaraa87.termspace.workspace")
    /// The workspace or group being dragged, from whichever window. SwiftUI hands a drop its data
    /// only once it is dropped, and a sidebar must know before that whether the item is one of its
    /// own (another window's is refused, with no bar). Set when a drag starts, so while a drag of
    /// `dragType` is over a sidebar it is that drag's.
    static var dragged: UUID?
    /// What a row's or a header's drag carries: its id, under `dragType` alone. Visible to every
    /// process: AppKit's drag pasteboard is the system's, and a process-only representation may not
    /// reach it.
    static func dragItem(_ id: UUID) -> NSItemProvider {
        dragged = id
        let item = NSItemProvider()
        item.registerDataRepresentation(forTypeIdentifier: dragType.identifier, visibility: .all) { done in
            done(Data(id.uuidString.utf8), nil)
            return nil
        }
        return item
    }
    /// The id a drag's data names (what `dragItem` carries); nil for anything else.
    nonisolated static func droppedID(_ data: Data?) -> UUID? { data.flatMap { String(data: $0, encoding: .utf8) }.flatMap(UUID.init(uuidString:)) }
    /// Whether a drop is this process's own drag: its data names the item `dragged` named when it
    /// was dropped. Another build of the app (Debug beside Release: the same type) carries ids this
    /// list may also hold, while this one's `dragged` is left from an earlier drag.
    nonisolated static func isOwnDrop(_ data: Data?, expected: UUID?) -> Bool { droppedID(data).map { $0 == expected } ?? false }
    /// Whether a dragged workspace or group can be dropped in this list: only one of its own, as a
    /// tab only in its own workspace's strip (moving between windows is not built).
    func accepts(id: UUID?) -> Bool { items.contains { $0.id == id || $0.group?.id == id } }
    /// What a drop of the workspace or group `dragged` runs on a row or a header (`target` nil: the
    /// empty space under the rows), with the pointer `y` points below the target's top edge: on its
    /// lower half a workspace goes below. A group goes whole and never into a group: above another
    /// group's header (either half), above or below a row in no group, or last; a row in a group and
    /// its own header refuse it. nil = refused (`accepts`). What the drop's delegate asks, so the
    /// self-test asks it too.
    func dropCommand(_ dragged: UUID?, on target: UUID?, y: CGFloat) -> SidebarCommand? {
        guard let dragged, accepts(id: dragged) else { return nil }
        let row = items.first { $0.id == target }
        // The empty space has no halves; a target that is no workspace is a group's header.
        var below = target != nil && y > (row == nil ? Self.groupHeaderHeight : Self.rowHeight) / 2
        if !items.contains(where: { $0.id == dragged }), let target {
            guard row.map({ $0.group == nil }) ?? (target != dragged) else { return nil }
            if row == nil { below = false }
        }
        return .drop(dragged, on: target, below: below)
    }

    /// The right-click menu of a workspace's row or of a group's header, from the items (empty for
    /// an id not here). What the row and the header draw, and what the self-test reads.
    func menu(of id: UUID) -> [SidebarMenuItem] {
        if let index = items.firstIndex(where: { $0.id == id }) {
            let names = Dictionary(items.compactMap { $0.group.map { ($0.id, $0.name) } }, uniquingKeysWith: { first, _ in first })
            return SidebarMenu.workspace(at: index, ids: items.map(\.id), names: items.map(\.name), colors: items.map(\.color),
                                         groups: items.map { $0.group?.id }, groupNames: names)
        }
        guard let group = items.first(where: { $0.group?.id == id })?.group else { return [] }
        return SidebarMenu.group(group.id, groups: items.map { $0.group?.id }, color: group.color, collapsed: group.collapsed)
    }

    /// What a click on a menu item does: a rename and a close as the row's own, the rest through `act`.
    func perform(_ command: SidebarCommand?) {
        switch command {
        case .rename(let id): beginRename(id)
        case .close(let id): close(id)
        case let command?: act(command)
        case nil: break
        }
    }

    /// The app's colours when this value was made. Part of the value, not read from `Palette`
    /// while drawing: SwiftUI draws a view again only when its value has changed.
    var chrome = Palette.current
    /// The shortcuts when this value was made, for the same reason.
    var shortcuts = Shortcuts.current
    private var text: Color { Color(nsColor: chrome.text) }
    private var secondary: Color { Color(nsColor: chrome.secondary) }
    private var muted: Color { Color(nsColor: chrome.muted) }
    private var accent: Color { Color(nsColor: chrome.accent) }
    private var hairline: Color { Color(nsColor: chrome.hairline) }
    /// A notification ("needs you") is marked in the theme's warning colour, a bell in grey.
    private func dotColor(_ attention: Int) -> Color { attention >= 2 ? waitingColor : muted }
    private var waitingColor: Color { Color(nsColor: chrome.warning) }

    /// What a row says about its terminals, at the end of its name's line (and a folded group's
    /// header, for the workspaces it hides): a session waiting for the user (a hand, with how many
    /// when more than one), a bell, or terminals at work. One state, the most pressing.
    @ViewBuilder private func badge(attention: Int, waiting: Int, working: Int) -> some View {
        if attention >= 2 {
            HStack(spacing: 3) {
                Image(systemName: "hand.raised.fill")
                if waiting > 1 { Text(verbatim: "\(waiting)") }
            }
            // The window colour on the amber: dark on the dark themes' light amber, light on the light
            // themes' dark amber (white on the dark themes' amber would be 1.7:1).
            .font(.system(size: 9.5, weight: .bold)).foregroundStyle(Color(nsColor: chrome.window))
            .padding(.horizontal, 6).frame(height: 17).background(Capsule().fill(waitingColor))
            .help(waiting > 1 ? "\(waiting) terminals here are waiting for you" : "A terminal here is waiting for you")
        } else if attention == 1 {
            Image(systemName: "bell.fill").font(.system(size: 10)).foregroundStyle(muted).help("A terminal here rang its bell")
        } else if working > 0 {
            ProgressView().controlSize(.mini).help(working == 1 ? "1 terminal at work" : "\(working) terminals at work")
        }
    }
    /// Both glyph columns are this wide, so the header's title lines up with the row names.
    private static let glyphWidth: CGFloat = 18
    private static let listPadding: CGFloat = 8, rowPadding: CGFloat = 10
    /// Where a row's name starts, from the sidebar's left edge: list padding, row padding, glyph, gap.
    static let nameLeading: CGFloat = listPadding + rowPadding + glyphWidth + 8
    /// The middle of a group header's fold arrow, from the sidebar's left edge: in the row padding,
    /// left of the glyph column.
    static let foldX: CGFloat = listPadding + rowPadding / 2

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Image(systemName: "square.stack.3d.up").font(.system(size: 12)).foregroundStyle(secondary)
                    .frame(width: Self.glyphWidth).padding(.trailing, 8).accessibilityHidden(true)
                // The title fills the space itself: a spacer would cost a gap on each side, and
                // in the narrowest sidebar the title would then be cut short.
                Text("Workspaces").font(.system(size: 13, weight: .medium)).foregroundStyle(text)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
                Button(action: add) { Image(systemName: "plus").frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .foregroundStyle(secondary)
                    .help(Shortcuts.hint("New workspace", "workspace.new", in: shortcuts))
                    .accessibilityLabel("New workspace")
            }
            .padding(.leading, Self.listPadding + Self.rowPadding).padding(.trailing, 6)
            .frame(height: Self.headerHeight)
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 0) {
                        VStack(spacing: Self.rowSpacing) {
                            // Each row by its workspace's or its group's id, never by its place, so a
                            // row that moves stays the same view.
                            ForEach(rows.map { (id: id(of: $0), row: $0) }, id: \.id) { entry in
                                switch entry.row {
                                case .header(let n): if let group = items[n].group { header(group) }
                                case .workspace(let n, let indented): row(items[n], indented: indented)
                                }
                            }
                        }
                        .padding(.horizontal, Self.listPadding)
                        // The empty space below the rows: a double-click there opens a workspace, as
                        // the "+" does. A sibling below the rows, never behind them, so a click on a
                        // row, in a gap between two rows or in the gap under the last one never
                        // reaches it. Hidden from VoiceOver, which has the "+".
                        // ponytail: with more rows than fit, all that is left of it is a 10 pt strip at
                        // the end of the scrolled list, under the 6 pt gap, so the list scrolls 16 pt
                        // further than its rows; the "+" and ⌘N remain.
                        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                            .onTapGesture(count: 2, perform: add)
                            // A workspace dropped here goes last, in no group. The bar is drawn in
                            // the gap under the last row, which takes the drop too, as wide as a row
                            // in no group (the bar below a group's last row starts at its indent).
                            .overlay { dropBar(nil).padding(.horizontal, Self.listPadding) }
                            .padding(.top, Self.rowSpacing)
                            .onDrop(of: [Self.dragType], delegate: SidebarDrop(target: nil, view: self, mark: $dropMark))
                            .accessibilityHidden(true)
                    }
                    // At least as tall as the list's space, so the filler reaches the Claude tools, or
                    // the footer with none.
                    .frame(minHeight: geo.size.height, alignment: .top)
                }
            }
            if !tools.isEmpty { toolsPanel }
            footer
                .font(.system(size: 11)).foregroundStyle(secondary).lineLimit(1)
                .padding(.horizontal, 14).frame(height: Self.footerHeight)
                .overlay(alignment: .top) { hairline.frame(height: 1) }
        }
        // A flush column: no card around it. The window draws the line on its inner edge.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: chrome.sidebar))
    }

    /// The pinned tools: a button each that types its command into the focused tab while Claude Code
    /// runs there, never run (`TerminalWindow.typeTool`). Exactly `toolsPanelHeight` high; more pins
    /// than fit scroll.
    private var toolsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Claude tools").font(.system(size: 11, weight: .semibold)).foregroundStyle(secondary)
                .frame(height: 14)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 2), spacing: 6) {
                    ForEach(tools, id: \.self) { command in
                        Button { act(.tool(command)) } label: {
                            Text(verbatim: command).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                .padding(.horizontal, 7)
                                .frame(maxWidth: .infinity, minHeight: Self.toolHeight, maxHeight: Self.toolHeight, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 5).fill(hairline))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(text)
                        .help("Types \(command) into the focused Claude Code tab, not run")
                        .accessibilityLabel("Type \(command) into Claude Code")
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.toolsPanelHeight(tools.count), alignment: .top)
        .overlay(alignment: .top) { hairline.frame(height: 1) }
    }

    /// A dot and what it stands for, at the right of the footer.
    private func mark(_ color: Color, _ words: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(words)
        }
    }

    @ViewBuilder private var footer: some View {
        let count = HStack(spacing: 6) {
            Image(systemName: "terminal").font(.system(size: 12)).accessibilityHidden(true)
            Text(Self.countText(items.count))
        }
        let attention = Self.attentionText(items), working = Self.workingText(items)
        if attention == nil && working == nil {
            count.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let marks = HStack(spacing: 10) {
                if let attention { mark(dotColor(items.map(\.attention).max() ?? 0), attention) }
                if let working { mark(Color(nsColor: chrome.working), working) }
            }
            // When the sidebar is too narrow for both, the count gives way: half a count
            // ("12 work…") says less than none.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) { count; Spacer(minLength: 8); marks }
                marks.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    /// The id a row is drawn under: its workspace's, or for a header its group's.
    private func id(of row: SidebarOrder.Row) -> UUID {
        switch row {
        case .header(let n): items[n].group?.id ?? items[n].id
        case .workspace(let n, _): items[n].id
        }
    }

    /// A group's header: one line, no fill, never selected. The fold arrow in the row padding, the
    /// group's dot in the glyph column when it has a colour (in line with a row's), its name where
    /// the rows' names start, and at the end the badge of the workspaces it hides. A click from its
    /// left edge to just before the name folds or unfolds; a double-click on the rest renames the
    /// group, as on a row, and a single click there does nothing; right-click gives its menu; a drag
    /// moves the group whole (`dropCommand`). A workspace dropped on its upper half goes just above
    /// the group, in none; on its lower half, first in the group. Another group dropped on it goes
    /// just above it.
    private func header(_ group: SidebarGroup) -> some View {
        let marks = headerMarks(group.id)
        return HStack(spacing: 0) {
            Button { act(.fold(group.id)) } label: {
                HStack(spacing: 0) {
                    Image(systemName: group.collapsed ? "chevron.right" : "chevron.down").font(.system(size: 10)).foregroundStyle(secondary)
                        .frame(width: Self.rowPadding)
                    Color.clear.frame(width: Self.glyphWidth, height: 10)
                        .overlay { if let color = group.color { Circle().fill(Color(nsColor: chrome.workspace(color))).frame(width: 10, height: 10) } }
                }
                // To 4 pt before the name: the name and its double-click start after that.
                .padding(.trailing, 4)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack(spacing: 6) {
                Text(group.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(text)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                badge(attention: marks.attention, waiting: marks.waiting, working: marks.working)
            }
            .padding(.leading, 4).padding(.trailing, 12)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { beginRename(group.id) }
        }
        .frame(height: Self.groupHeaderHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(forGroup: group.name, count: items.filter { $0.group?.id == group.id }.count, folded: group.collapsed, color: group.color,
                                                    attention: marks.attention, working: marks.working))
        .accessibilityAddTraits(.isHeader)
        .contextMenu { menuItems(menu(of: group.id)) }
        .onDrag { Self.dragItem(group.id) }
        .overlay { dropBar(group.id, intoGroup: true) }
        .onDrop(of: [Self.dragType], delegate: SidebarDrop(target: group.id, view: self, mark: $dropMark))
    }

    @ViewBuilder private func row(_ item: SidebarItem, indented: Bool) -> some View {
        let selected = item.id == currentID
        // On the name's baseline, so the folder sits on the name's line and not between the two.
        let color = Self.shownColor(of: item)
        let label = HStack(alignment: .firstTextBaseline, spacing: 8) {
            // A colour: a dot where the folder is. The folder stays, unseen, so the dot sits on the
            // name's line and the name does not move.
            Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(selected ? accent : secondary)
                .opacity(color == nil ? 1 : 0)
                .overlay { if let color { Circle().fill(Color(nsColor: chrome.workspace(color))).frame(width: 10, height: 10) } }
                .frame(width: Self.glyphWidth).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                // Every name in the full text colour: the fill and its accent border say which one is selected.
                HStack(spacing: 6) {
                    Text(item.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    badge(attention: item.attention, waiting: item.waiting, working: item.working).accessibilityHidden(true)
                }
                HStack(spacing: 4) {
                    // The branch when the folder is in a git repository, otherwise where the folder is.
                    HStack(spacing: 3) {
                        if let branch = item.branch {
                            Image(systemName: "arrow.triangle.branch").font(.system(size: 10)).accessibilityHidden(true)
                            Text(item.repo.map { "\(branch) · \($0)" } ?? branch)
                        } else {
                            Text(item.path).truncationMode(.head)
                        }
                    }
                    // The texts fill the row themselves (a spacer would take a gap away from long names).
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.system(size: 11)).foregroundStyle(secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, Self.rowPadding).padding(.trailing, 12)
        .frame(height: Self.rowHeight)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color(nsColor: chrome.activeSurface) : hovered == item.id ? Color(nsColor: chrome.elevated) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? accent : .clear))
        // A hairline in the middle of the gap below the row. Drawn over the row's edge, so it
        // moves nothing: `place(of:)` stays exact.
        .overlay(alignment: .bottom) { hairline.frame(height: 1).offset(y: Self.rowSpacing / 2 + 0.5) }
        .contentShape(Rectangle())

        Button { select(item.id) } label: { label }
            .buttonStyle(.plain)
            // A double-click renames, like on a tab. Alongside the button, not instead of it: the
            // first click still selects at once, with no wait to see whether a second one follows.
            .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename(item.id) })
            // A drag moves the workspace in this window's list (`SidebarDrop`); a click, a
            // double-click and a right-click do what they did without it.
            // ponytail: a row scrolled out of sight is not a target (no auto-scroll), and the 6 pt
            // gaps between rows take no drop (the rows on either side do). The menus reach every place.
            .onDrag { Self.dragItem(item.id) }
            .accessibilityLabel(Self.accessibilityLabel(for: item))
            .accessibilityAddTraits(selected ? .isSelected : [])
        // The row shows the branch when it knows one, so the folder stays one hover away.
        .help(item.path)
        .onHover { hovered = $0 ? item.id : (hovered == item.id ? nil : hovered) }
        .contextMenu { menuItems(menu(of: item.id)) }
        .overlay { dropBar(item.id) }
        .padding(.leading, indented ? Self.groupIndent : 0)
        // A workspace dropped on its upper half goes just above it, on its lower half just below,
        // in its group (in none when it is in none).
        .onDrop(of: [Self.dragType], delegate: SidebarDrop(target: item.id, view: self, mark: $dropMark))
    }

    /// The 2 pt accent bar in the middle of the gap above or below where a drag would drop (as the
    /// tab strip draws one between tabs). Over the gap and the row's edge, so it moves nothing.
    @ViewBuilder private func dropBar(_ target: UUID?, intoGroup: Bool = false) -> some View {
        if let mark = dropMark, mark.target == target {
            accent.frame(height: 2)
                // Under a header the workspace goes into the group: the bar starts where its rows do.
                .padding(.leading, intoGroup && mark.below ? Self.groupIndent : 0)
                .frame(maxHeight: .infinity, alignment: mark.below ? .bottom : .top)
                // Above the first row there is no gap (the list starts at its edge): there the bar
                // is drawn just inside it, where the list does not cut it off.
                .offset(y: mark.below ? Self.rowSpacing / 2 + 1 : rows.first.map(id(of:)) == target ? 0 : -(Self.rowSpacing / 2 + 1))
                .allowsHitTesting(false)
        }
    }

    /// A menu drawn from its data, two levels deep: a separator, a submenu, a ticked item (a
    /// toggle that is on), or a button; an item without a command (a title) is off.
    @ViewBuilder private func menuItems(_ items: [SidebarMenuItem]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            if item.children.isEmpty {
                menuItem(item)
            } else {
                Menu(item.title) { ForEach(Array(item.children.enumerated()), id: \.offset) { _, child in menuItem(child) } }
                    .disabled(!item.enabled)
            }
        }
    }

    @ViewBuilder private func menuItem(_ item: SidebarMenuItem) -> some View {
        if item.title.isEmpty {
            Divider()
        } else if item.ticked {
            Toggle(item.title, isOn: Binding(get: { true }, set: { _ in perform(item.command) })).disabled(!item.enabled || item.command == nil)
        } else {
            Button(item.title) { perform(item.command) }.disabled(!item.enabled || item.command == nil)
        }
    }
}

/// A drop on a workspace's row, a group's header or the empty space under the rows (`target` nil).
/// Only a workspace or a group of this list is taken, and which half of its target the pointer is
/// in decides where it goes (`SidebarView.dropCommand`); the bar shows it.
private struct SidebarDrop: DropDelegate {
    let target: UUID?
    let view: SidebarView
    @Binding var mark: (target: UUID?, below: Bool)?

    private func command(_ info: DropInfo) -> SidebarCommand? { view.dropCommand(SidebarView.dragged, on: target, y: info.location.y) }
    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [SidebarView.dragType]) && command(info) != nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard case .drop(_, _, let below)? = command(info) else { return DropProposal(operation: .forbidden) }
        mark = (target, below)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { if mark?.target == target { mark = nil } }
    func performDrop(info: DropInfo) -> Bool {
        mark = nil
        let command = command(info), expected = SidebarView.dragged
        SidebarView.dragged = nil
        guard let command, let provider = info.itemProviders(for: [SidebarView.dragType]).first else { return false }
        // Acts only on this process's own drag (`isOwnDrop`), once its data is read.
        nonisolated(unsafe) let act = view.act
        _ = provider.loadDataRepresentation(forTypeIdentifier: SidebarView.dragType.identifier) { data, error in
            let own = SidebarView.isOwnDrop(data, expected: expected)
            if let error { NSLog("[Termspace] could not read a sidebar drop: %@", "\(error)") }
            DispatchQueue.main.async { if own { act(command) } }
        }
        return true
    }
}

/// Hosts the SwiftUI sidebar, and owns the name field for a rename. A click in it works on the
/// first try even when the window is not key.
final class SidebarHost: NSHostingView<SidebarView>, NSTextFieldDelegate, ChromeColored {
    /// The name field while a workspace or a group is being renamed. Return keeps the name, Esc
    /// drops it, a click somewhere else keeps it; an empty name keeps the old one.
    let nameField = NSTextField()
    private(set) var renaming: UUID?
    /// The workspace whose row lingers (`SidebarView.lingering`), carried onto every new state of the
    /// list until a double-click's time has passed since the last click that moved the selection.
    private var lingering: UUID?, lingerTurn = 0
    /// True while a click on a row selects its workspace: only a click lingers a row.
    private var selecting = false

    required init(rootView: SidebarView) {
        super.init(rootView: rootView)
        sizingOptions = [] // the window's size is ours to decide, not the sidebar's
        // The sidebar starts right under the system's title strip. No safe-area inset, however
        // the system measures that strip: the rows must be exactly where `place(of:)` says.
        safeAreaRegions = []
        nameField.isBordered = false
        nameField.focusRingType = .none
        nameField.font = .systemFont(ofSize: 13, weight: .semibold)
        nameField.lineBreakMode = .byTruncatingTail
        nameField.usesSingleLineMode = true
        nameField.drawsBackground = true
        nameField.delegate = self
        nameField.isHidden = true
        nameField.setAccessibilityLabel("Workspace name")
        addSubview(nameField)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Shows a new state of the list. The field follows its row or header to where it is now. A
    /// workspace that closed while it was being renamed (its last shell exited), or a group that
    /// ended (ungrouped, or its last workspace left), takes the field with it; a workspace that is
    /// still here but whose row went (its group folded) keeps what was typed. Either way the
    /// keyboard goes back to the terminal.
    func show(_ view: SidebarView) {
        var view = view
        // On the next turn of the run loop: the request comes from inside a click, and when that
        // click finishes, SwiftUI takes the keyboard back from a field that took it meanwhile.
        view.beginRename = { [weak self] id in Task { @MainActor in self?.beginRename(id) } }
        let select = view.select
        view.select = { [weak self] id in self?.selecting = true; select(id); self?.selecting = false }
        // A click on a row took the selection from the one row of a folded group: that row stays a
        // double-click's time, so the rows below do not move up under the pointer and a second click
        // lands on the row the first one selected. Each click that moves the selection meanwhile
        // starts the time again. Then the list is shown without it, through here, so a name field
        // follows its row or, on the row that went, keeps what was typed.
        if selecting, let left = rootView.currentID, left != view.currentID {
            if rootView.place(of: left) != nil, view.place(of: left) == nil { lingering = left }
            if lingering != nil {
                lingerTurn += 1
                let turn = lingerTurn
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                    guard let self, self.lingerTurn == turn else { return }
                    self.lingering = nil
                    self.show(self.rootView)
                }
            }
        }
        view.lingering = lingering
        rootView = view
        guard let id = renaming else { return }
        if view.place(of: id) != nil { placeNameField() }
        // Closed, moved away, or a group that ended: nothing is left to name.
        else if view.name(of: id) == nil { endRename(save: false, giveKeyboardBack: true) }
        // Still this window's, but its row is not on show any more (its group was folded, or it was
        // the one row of a folded group and another workspace came on screen; after a click, once its
        // row stopped lingering): what was typed is kept, as Return keeps it. Saving redraws the list
        // from inside this redraw; `TerminalWindow.workspacesChanged` is written for that.
        else { endRename(save: true, giveKeyboardBack: true) }
    }

    /// The name field's colours; an open one follows a change of theme or appearance (the list
    /// itself is drawn again from its state).
    func applyChrome() {
        nameField.textColor = Palette.text
        nameField.backgroundColor = Palette.activeTab
    }

    /// A workspace's id or a group's; nothing for one that has no row on show.
    func beginRename(_ id: UUID) {
        guard let place = rootView.place(of: id), let name = rootView.name(of: id) else { return }
        if renaming != nil { endRename(save: true, giveKeyboardBack: false) }
        renaming = id
        nameField.stringValue = name
        nameField.setAccessibilityLabel(place.header ? "Group name" : "Workspace name")
        applyChrome()
        placeNameField()
        nameField.isHidden = false
        window?.makeFirstResponder(nameField)
    }

    // ponytail: the field sits where its row is in an unscrolled list. With more rows than fit, a
    // row scrolled down gets its field in the wrong place; ask the list for the row's frame (a
    // geometry preference) if anyone keeps that many.
    private func placeNameField() {
        guard let id = renaming, let place = rootView.place(of: id) else { return }
        // A workspace's name is the upper of its row's two lines: its middle is 9.5 pt above the
        // row's (measured: in a 52 pt row the name's line runs from 8.5 to 24.5 pt). A group's
        // header is one line.
        let nameLine = place.header ? place.center : place.center - 9.5
        let x = place.nameLeading - 3
        nameField.frame = NSRect(x: x, y: (isFlipped ? nameLine : bounds.height - nameLine) - 10, width: max(40, bounds.width - x - 12), height: 20)
    }

    override func layout() {
        super.layout()
        placeNameField()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        nameField.abortEditing()
        endRename(save: false, giveKeyboardBack: true)
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Ended by a key (Return, Tab): the keyboard goes back to the terminal. Ended by a click
        // somewhere else: it stays where the user put it.
        let byKey = (obj.userInfo?["NSTextMovement"] as? Int ?? 0) != NSTextMovement.other.rawValue
        endRename(save: true, giveKeyboardBack: byKey)
    }

    /// Keeps the name being typed, as Return does. For a workspace about to leave this list
    /// (Move Workspace to New Window): once it is gone, `show` would drop what was typed.
    func commitRename() { endRename(save: true, giveKeyboardBack: true) }

    private func endRename(save: Bool, giveKeyboardBack: Bool) {
        guard let id = renaming else { return }
        renaming = nil
        nameField.isHidden = true
        if save { rootView.rename(id, nameField.stringValue) }
        if giveKeyboardBack { rootView.editingEnded() }
    }
}
