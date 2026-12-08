import CoreGraphics
import Foundation

/// What an item of a sidebar menu, or a drop on the list, asks for, by id. Resolved against the
/// window's store when it runs (`TerminalWindow.sidebarCommand`), so a workspace that closed while
/// its menu was open (or while it was dragged) changes nothing. An id is a workspace's or a sidebar group's (two UUIDs never meet).
enum SidebarCommand: Equatable, Sendable {
    /// `rename` takes a group's id too.
    case rename(UUID), close(UUID)
    /// A workspace's own colour, or a group's; nil = none.
    case color(UUID, WorkspaceColor?)
    /// A group of this one workspace, where it is.
    case newGroup(UUID)
    /// The workspace (first) joins a group, or a workspace in no group (second): `Group with`.
    case join(UUID, UUID)
    /// The workspace leaves its group.
    case leave(UUID)
    /// The group goes; its workspaces stay where they are.
    case ungroup(UUID)
    /// A group folds, or unfolds when it is folded.
    case fold(UUID)
    /// One place up (-1) or down (1): a workspace among its group's workspaces, or in none among
    /// the others; a group whole (`SidebarOrder.Move`'s `up` / `down`, `groupUp` / `groupDown`).
    case step(UUID, Int)
    /// A workspace, or a group whole, dropped on a workspace's row or a group's header (nil = the
    /// empty space under the rows), on its lower half when `below`.
    case drop(UUID, on: UUID?, below: Bool)
    /// A pinned tool's button (Settings › Claude Tools): its command, typed into the focused Claude Code tab.
    case tool(String)
}

/// One item of a sidebar menu, as data: no test can open a SwiftUI context menu, so the words,
/// ticks and commands are checked here and `SidebarView` only draws them.
struct SidebarMenuItem: Equatable {
    /// "" = a separator.
    var title: String
    /// nil = a separator, a title or a submenu's parent.
    var command: SidebarCommand?
    var enabled = true
    var ticked = false
    /// A submenu.
    var children: [SidebarMenuItem] = []
}

// ponytail: no key, menu-bar item or palette row for colours, groups or moving a workspace up or
// down; they are right-click only (and a workspace can be dragged). Add table rows without a default key (workspace.moveUp, …) when someone asks for one.
enum SidebarMenu {
    /// The menu of the workspace at `index`, from what the sidebar's items hold (one entry each,
    /// in the list's order): its own colour, and its group's id (a group's workspaces are
    /// neighbours) with each group's name.
    static func workspace(at index: Int, ids: [UUID], names: [String], colors: [WorkspaceColor?], groups: [UUID?],
                          groupNames: [UUID: String]) -> [SidebarMenuItem] {
        guard [names.count, colors.count, groups.count].allSatisfy({ $0 == ids.count }), ids.indices.contains(index) else { return [] }
        let id = ids[index], group = groups[index]
        // Group with: this window's other groups, then its other workspaces in no group, each in
        // the list's order, under a title of its own that is there only with its list.
        var seen = Set<UUID>()
        let otherGroups = groups.compactMap { $0 }.filter { $0 != group && seen.insert($0).inserted }
        let loose = ids.indices.filter { $0 != index && groups[$0] == nil }
        let targets = (otherGroups.isEmpty ? [] : [SidebarMenuItem(title: "Groups", enabled: false)]
            + otherGroups.map { SidebarMenuItem(title: groupNames[$0] ?? "", command: .join(id, $0)) })
            + (loose.isEmpty ? [] : [SidebarMenuItem(title: "Workspaces", enabled: false)]
                + loose.map { SidebarMenuItem(title: names[$0], command: .join(id, ids[$0])) })
        // In a group, no colour of its own shows the group's: "None" would not be true there.
        return [SidebarMenuItem(title: "Rename…", command: .rename(id)),
                SidebarMenuItem(title: "Colour", children: colours(id, colors[index], none: group == nil ? "None" : "Same as Group")),
                SidebarMenuItem(title: "")]
            + (group == nil ? [SidebarMenuItem(title: "New Group", command: .newGroup(id))] : [])
            + (targets.isEmpty ? [] : [SidebarMenuItem(title: "Group with", children: targets)])
            + (group == nil ? [] : [SidebarMenuItem(title: "Remove from Group", command: .leave(id))])
            + [SidebarMenuItem(title: ""),
               step("Move Up", id, -1, .up, at: index, in: groups),
               step("Move Down", id, 1, .down, at: index, in: groups),
               SidebarMenuItem(title: ""),
               SidebarMenuItem(title: "Close Workspace", command: .close(id))]
    }

    /// The menu of a group's header, from the list's groups (one entry per workspace, in order).
    /// Ungroup closes nothing, so it asks nothing.
    static func group(_ id: UUID, groups: [UUID?], color: WorkspaceColor?, collapsed: Bool) -> [SidebarMenuItem] {
        let first = groups.firstIndex(of: id)
        return [SidebarMenuItem(title: "Rename…", command: .rename(id)),
                SidebarMenuItem(title: "Colour", children: colours(id, color, none: "None")),
                SidebarMenuItem(title: collapsed ? "Expand Group" : "Collapse Group", command: .fold(id)),
                SidebarMenuItem(title: ""),
                step("Move Group Up", id, -1, .groupUp, at: first, in: groups),
                step("Move Group Down", id, 1, .groupDown, at: first, in: groups),
                SidebarMenuItem(title: ""),
                SidebarMenuItem(title: "Ungroup", command: .ungroup(id))]
    }

    /// A Move item: off where the move would leave the list as it is (`SidebarOrder.apply`), at an
    /// edge of the list or of its group. A step makes no group, so the new group's key is never used.
    private static func step(_ title: String, _ id: UUID, _ by: Int, _ move: SidebarOrder.Move<UUID>, at index: Int?, in groups: [UUID?]) -> SidebarMenuItem {
        let moves = index.map { SidebarOrder.apply(move, to: $0, in: groups, new: id) }.map { $0.order != Array(groups.indices) || $0.groups != groups }
        return SidebarMenuItem(title: title, command: .step(id, by), enabled: moves ?? false)
    }

    /// A tick on the colour it has, or on the first item when it has none.
    private static func colours(_ id: UUID, _ own: WorkspaceColor?, none: String) -> [SidebarMenuItem] {
        [SidebarMenuItem(title: none, command: .color(id, nil), ticked: own == nil)]
            + WorkspaceColor.allCases.map { SidebarMenuItem(title: $0.title, command: .color(id, $0), ticked: own == $0) }
    }

    /// The words, ticks and commands of both menus: a workspace with and without a colour of its
    /// own, alone in the window, in no group and in one, and Group with's two lists; a group's
    /// header open and folded; which Move items are off, at each edge of the list and of a group.
    static func selfCheck() -> [String] {
        var fails: [String] = []
        let ids = (0..<5).map { _ in UUID() }, g = UUID(), h = UUID()
        func menu(_ index: Int, _ colors: [WorkspaceColor?], groups: [UUID?] = [nil, nil]) -> [SidebarMenuItem] {
            workspace(at: index, ids: Array(ids.prefix(colors.count)), names: ["a", "b", "c", "d", "e"].prefix(colors.count).map { $0 },
                      colors: colors, groups: groups, groupNames: [g: "G", h: "H"])
        }
        func describe(_ items: [SidebarMenuItem]) -> String {
            items.map { "\($0.title)\($0.ticked ? " ✓" : "")\($0.enabled ? "" : " (off)")\($0.children.isEmpty ? "" : " [\(describe($0.children))]")" }.joined(separator: ", ")
        }
        func child(_ items: [SidebarMenuItem], _ title: String) -> [SidebarMenuItem] { items.first { $0.title == title }?.children ?? [] }
        /// Whether each Move item is on, top to bottom.
        func moving(_ items: [SidebarMenuItem]) -> [Bool] { items.filter { $0.title.hasPrefix("Move") }.map(\.enabled) }
        let names = ["None", "Red", "Green", "Blue", "Purple", "Pink"]

        // A workspace without a colour, in no group, beside another in none: at the top, so only
        // Move Down is on.
        let none = menu(0, [nil, .red])
        let colours = child(none, "Colour")
        let colourCommands: [SidebarCommand?] = [.color(ids[0], nil)] + WorkspaceColor.allCases.map { .color(ids[0], $0) }
        if none.map(\.title) != ["Rename…", "Colour", "", "New Group", "Group with", "", "Move Up", "Move Down", "", "Close Workspace"]
            || none.map(\.command) != [.rename(ids[0]), nil, nil, .newGroup(ids[0]), nil, nil, .step(ids[0], -1), .step(ids[0], 1), nil, .close(ids[0])]
            || colours.map(\.title) != names || colours.map(\.command) != colourCommands
            || colours.map(\.ticked) != [true, false, false, false, false, false]
            || !colours.allSatisfy(\.enabled) || none.map(\.enabled) != [true, true, true, true, true, true, false, true, true, true] || none.contains(where: \.ticked)
            || child(none, "Group with").map(\.title) != ["Workspaces", "b"]
            || child(none, "Group with").map(\.command) != [nil, .join(ids[0], ids[1])] || child(none, "Group with").map(\.enabled) != [false, true] {
            fails.append("a workspace without a colour has the menu \(describe(none))")
        }
        let pink = menu(1, [nil, .pink])
        let pinkColours = child(pink, "Colour")
        // At the bottom: only Move Up is on.
        if pinkColours.filter(\.ticked).map(\.title) != ["Pink"] || pinkColours.first?.command != .color(ids[1], nil) || pink.first?.command != .rename(ids[1])
            || moving(pink) != [true, false] {
            fails.append("a pink workspace has the menu \(describe(pink))")
        }
        if !menu(2, [nil, nil]).isEmpty { fails.append("a workspace that is not in the list has a menu") }
        // Alone in the window: nothing to group with, and nowhere to move.
        let alone = menu(0, [nil], groups: [nil])
        if alone.map(\.title) != ["Rename…", "Colour", "", "New Group", "", "Move Up", "Move Down", "", "Close Workspace"] || moving(alone) != [false, false] {
            fails.append("a workspace alone in the window has the menu \(describe(alone))")
        }

        // [a, b] in G, c in none, [d] in H, e in none. A member of G: Same as Group, no New Group,
        // Group with lists H and the two in no group, and Remove from Group. At its group's end it
        // moves up inside it and never down out of it.
        let five: [UUID?] = [g, g, nil, h, nil]
        let member = menu(1, [nil, nil, nil, nil, nil], groups: five)
        let memberColours = child(member, "Colour"), with = child(member, "Group with")
        if member.map(\.title) != ["Rename…", "Colour", "", "Group with", "Remove from Group", "", "Move Up", "Move Down", "", "Close Workspace"]
            || member[6].command != .step(ids[1], -1) || member[7].command != .step(ids[1], 1) || moving(member) != [true, false]
            || member[4].command != .leave(ids[1]) || memberColours.map(\.title) != ["Same as Group"] + names.dropFirst()
            || memberColours.first?.ticked != true || memberColours.first?.command != .color(ids[1], nil)
            || with.map(\.title) != ["Groups", "H", "Workspaces", "c", "e"] || with.map(\.enabled) != [false, true, false, true, true]
            || with.map(\.command) != [nil, .join(ids[1], h), nil, .join(ids[1], ids[2]), .join(ids[1], ids[4])] {
            fails.append("a workspace in a group has the menu \(describe(member))")
        }
        // In no group, among two groups: both are listed, and the other workspace in none. It moves
        // both ways, over a whole group.
        let between = menu(2, [nil, nil, .green, nil, nil], groups: five), loose = child(between, "Group with")
        if loose.map(\.title) != ["Groups", "G", "H", "Workspaces", "e"] || loose.map(\.command) != [nil, .join(ids[2], g), .join(ids[2], h), nil, .join(ids[2], ids[4])]
            || moving(between) != [true, true] {
            fails.append("a workspace in no group, beside two groups, can be grouped with \(describe(loose)) and moved \(moving(between))")
        }
        // At a group's top, under the top of the list or under one in none; last, under a group.
        let groupTop = menu(0, [nil, nil, nil, nil, nil], groups: five), underLoose = menu(1, [nil, nil, nil], groups: [nil, g, g])
        let last = menu(4, [nil, nil, nil, nil, nil], groups: five)
        if moving(groupTop) != [false, true] || moving(underLoose) != [false, true] || moving(last) != [true, false] {
            fails.append("Move Up and Move Down at a group's top are \(moving(groupTop)), below one in none \(moving(underLoose)), last below a group \(moving(last))")
        }
        // A group's only workspace, every other one in a group: only the Groups list, and a group of
        // one has no place to move to inside it.
        let onlyGroups = menu(0, [nil, nil, nil], groups: [g, h, h])
        if child(onlyGroups, "Group with").map(\.title) != ["Groups", "H"] || onlyGroups.map(\.title).contains("New Group") || moving(onlyGroups) != [false, false] {
            fails.append("a workspace whose window has only groups has the menu \(describe(onlyGroups))")
        }
        // In the window's one group with nothing else: no Group with at all.
        let together = menu(0, [nil, nil], groups: [g, g])
        if together.map(\.title) != ["Rename…", "Colour", "", "Remove from Group", "", "Move Up", "Move Down", "", "Close Workspace"] || moving(together) != [false, true] {
            fails.append("a workspace in the window's only group, with no other workspace, has the menu \(describe(together))")
        }

        // A group's header: Rename…, its colour, the fold, the two Move Group items, Ungroup. Folded,
        // the fold item says it unfolds. G is at the top, so it moves only down.
        let header = group(g, groups: five, color: .blue, collapsed: false), headerColours = child(header, "Colour")
        let headerCommands: [SidebarCommand?] = [.color(g, nil)] + WorkspaceColor.allCases.map { .color(g, $0) }
        if header.map(\.title) != ["Rename…", "Colour", "Collapse Group", "", "Move Group Up", "Move Group Down", "", "Ungroup"]
            || header.map(\.command) != [.rename(g), nil, .fold(g), nil, .step(g, -1), .step(g, 1), nil, .ungroup(g)] || moving(header) != [false, true]
            || headerColours.map(\.title) != names || headerColours.filter(\.ticked).map(\.title) != ["Blue"]
            || headerColours.map(\.command) != headerCommands
            || child(group(g, groups: five, color: nil, collapsed: false), "Colour").filter(\.ticked).map(\.title) != ["None"] {
            fails.append("a group's header has the menu \(describe(header))")
        }
        // H, a group of one between two in none, moves both ways.
        let folded = group(h, groups: five, color: nil, collapsed: true)
        if folded.map(\.title) != ["Rename…", "Colour", "Expand Group", "", "Move Group Up", "Move Group Down", "", "Ungroup"]
            || folded.map(\.command) != [.rename(h), nil, .fold(h), nil, .step(h, -1), .step(h, 1), nil, .ungroup(h)]
            || !folded.allSatisfy(\.enabled) || folded.contains(where: \.ticked) {
            fails.append("a folded group's header has the menu \(describe(folded))")
        }
        // A group last, the window's only unit, and one not in the list.
        let bottom = moving(group(h, groups: [nil, h, h], color: nil, collapsed: false)), only = moving(group(g, groups: [g, g], color: nil, collapsed: false))
        let gone = moving(group(g, groups: [h, nil], color: nil, collapsed: false))
        if bottom != [true, false] || only != [false, false] || gone != [false, false] {
            fails.append("Move Group Up and Move Group Down for a group last are \(bottom), alone \(only), not in the list \(gone)")
        }
        return fails
    }
}

/// The order of one window's sidebar, as pure rules over one entry per workspace in list order:
/// its sidebar group's key, or nil. A group's workspaces are neighbours (`isValid`), so a group
/// sits where its run sits. Generic over the key: `UUID` in the app, `Int` in the checks.
enum SidebarOrder {
    /// The list cut into its top-level units, in order: a workspace in no group alone, and each
    /// run of adjacent workspaces with the same group.
    static func runs<G: Hashable>(_ groups: [G?]) -> [Range<Int>] {
        var runs: [Range<Int>] = [], start = 0
        for i in groups.indices.dropFirst() where groups[i] == nil || groups[i] != groups[i - 1] {
            runs.append(start..<i)
            start = i
        }
        return groups.isEmpty ? [] : runs + [start..<groups.count]
    }

    /// No group is in two runs: the store's invariant.
    static func isValid<G: Hashable>(_ groups: [G?]) -> Bool {
        var seen = Set<G>()
        return runs(groups).allSatisfy { run in groups[run.lowerBound].map { seen.insert($0).inserted } ?? true }
    }

    /// Each workspace's group as a number, from 0 in list order (what the file keeps). Counted by
    /// runs, so a key met again after another unit is a new group.
    static func numbered<G: Hashable>(_ groups: [G?]) -> [Int?] {
        var numbers = [Int?](repeating: nil, count: groups.count), next = 0
        for run in runs(groups) where groups[run.lowerBound] != nil {
            for i in run { numbers[i] = next }
            next += 1
        }
        return numbers
    }

    enum Move<G: Hashable>: Equatable {
        /// A workspace in no group becomes a group of one, where it is.
        case newGroup
        /// It becomes the last workspace of that group.
        case into(G)
        /// Grouped with the workspace at that place: into its group, or a new group of the two.
        case with(Int)
        /// It leaves its group, to just below the group's last workspace.
        case out
        /// One place among its group's workspaces, or in none among the top-level units.
        case up, down
        /// Its whole group, one place among the top-level units.
        case groupUp, groupDown
        /// Dragged onto a row, on its lower half when `below` (a row's `indented` is not read); nil =
        /// the empty space under the rows.
        case drop(Row?, below: Bool)
        /// Its whole group dragged by the header onto a row: another group's header (just above
        /// that group), a workspace in no group (above it, or below on its lower half), or nil (the
        /// empty space: last). Never into a group: any other row changes nothing.
        case dropGroup(Row?, below: Bool)
    }

    /// The list after one move of the workspace at `index`: the old places in their new order, and
    /// each workspace's group in that order. `new` is the key of a group this move may make. A move
    /// that does not apply returns the list as it is.
    static func apply<G: Hashable>(_ move: Move<G>, to index: Int, in groups: [G?], new: G) -> (order: [Int], groups: [G?]) {
        let same = (Array(groups.indices), groups)
        guard groups.indices.contains(index) else { return same }
        let own = groups[index]
        /// The moved one taken out and put back just below the old place `below` (at the top when
        /// nil) in `group`; the old place `partner` gets that group too.
        func put(below: Int?, in group: G?, partner: Int? = nil) -> (order: [Int], groups: [G?]) {
            var order = groups.indices.filter { $0 != index }
            order.insert(index, at: below.flatMap { order.firstIndex(of: $0).map { $0 + 1 } } ?? 0)
            return (order, order.map { $0 == index || $0 == partner ? group : groups[$0] })
        }
        /// The last workspace of a group other than the moved one.
        func last(of key: G) -> Int? { groups.indices.last { $0 != index && groups[$0] == key } }
        switch move {
        case .newGroup:
            return own == nil ? (Array(groups.indices), groups.indices.map { $0 == index ? new : groups[$0] }) : same
        case .into(let key):
            guard own != key, let end = last(of: key) else { return same }
            return put(below: end, in: key)
        case .with(let other):
            guard other != index, groups.indices.contains(other) else { return same }
            if let key = groups[other] { return apply(.into(key), to: index, in: groups, new: new) }
            return put(below: other, in: new, partner: other)
        case .out:
            guard let key = own else { return same }
            // The group's only or last workspace stays where it is.
            return put(below: last(of: key) ?? (index == 0 ? nil : index - 1), in: nil)
        case .up, .down, .groupUp, .groupDown:
            let step = move == .up || move == .groupUp ? -1 : 1
            if own != nil, move == .up || move == .down {
                // Never out of its group.
                guard groups.indices.contains(index + step), groups[index + step] == own else { return same }
                var order = Array(groups.indices)
                order.swapAt(index, index + step)
                return (order, order.map { groups[$0] })
            }
            // A workspace in no group has no group to move.
            guard own != nil || move == .up || move == .down else { return same }
            // Its unit (itself, or its whole group) swaps with the unit beside it, so it steps over
            // a whole group and never enters it.
            var units = runs(groups)
            guard let unit = units.firstIndex(where: { $0.contains(index) }), units.indices.contains(unit + step) else { return same }
            units.swapAt(unit, unit + step)
            let order = units.flatMap { Array($0) }
            return (order, order.map { groups[$0] })
        case .drop(let target, let below):
            // Just above the old place `spot.at` (`groups.count`: the end), in `spot.group`. On a workspace's
            // row: above or below it, in its group. On a header (above the group's first workspace):
            // above the group in none, or on its lower half first in the group. On the empty space:
            // last, in none. Next to a workspace of its group, or between two units: never inside
            // another group, so no group is cut in two (case 2 runs every drop on every row).
            let spot: (at: Int, group: G?)
            switch target {
            case nil: spot = (groups.count, nil)
            case .workspace(let t, _)? where groups.indices.contains(t): spot = (below ? t + 1 : t, groups[t])
            case .header(let n)? where groups.indices.contains(n): spot = (n, below ? groups[n] : nil)
            default: return same
            }
            var order = groups.indices.filter { $0 != index }
            order.insert(index, at: order.firstIndex { $0 >= spot.at } ?? order.count)
            return (order, order.map { $0 == index ? spot.group : groups[$0] })
        case .dropGroup(let target, let below):
            // The units without the moved one's group, which goes back in whole before the unit at
            // `at` (`rest.count`: the end). Between two units, so it is never inside another group.
            var units = runs(groups)
            guard let own, let unit = units.firstIndex(where: { $0.contains(index) }) else { return same }
            let moved = units.remove(at: unit)
            let unitOf = { (i: Int) in units.firstIndex { $0.contains(i) } }
            let at: Int?
            switch target {
            case nil: at = units.count
            case .workspace(let t, _)? where groups.indices.contains(t) && groups[t] == nil: at = unitOf(t).map { below ? $0 + 1 : $0 }
            case .header(let n)? where groups.indices.contains(n) && groups[n] != nil && groups[n] != own: at = unitOf(n)
            default: at = nil
            }
            guard let at else { return same }
            units.insert(moved, at: at)
            let order = units.flatMap { Array($0) }
            return (order, order.map { groups[$0] })
        }
    }

    /// A row of the sidebar: a group's header above workspace n, or workspace n.
    enum Row: Equatable { case header(Int), workspace(Int, indented: Bool) }

    /// The rows on show, top to bottom: a header above each group's first workspace, its
    /// workspaces indented under it; of a folded group's workspaces only one: the one on screen
    /// (`current`), else the one a click on another row just took the selection from (`lingering`).
    static func rows<G: Hashable>(_ groups: [G?], folded: Set<G>, current: Int?, lingering: Int? = nil) -> [Row] {
        runs(groups).flatMap { run -> [Row] in
            guard let key = groups[run.lowerBound] else { return [.workspace(run.lowerBound, indented: false)] }
            let one = [current, lingering].compactMap { $0 }.first { run.contains($0) }
            let shown = folded.contains(key) ? (one.map { [$0] } ?? []) : Array(run)
            return [.header(run.lowerBound)] + shown.map { .workspace($0, indented: true) }
        }
    }

    /// The middle of each row from the top of the sidebar: rows stacked from `top`, `spacing` apart.
    static func centers(_ rows: [Row], top: CGFloat, row: CGFloat, header: CGFloat, spacing: CGFloat) -> [CGFloat] {
        var y = top
        return rows.map { r in
            let height: CGFloat
            if case .header = r { height = header } else { height = row }
            defer { y += height + spacing }
            return y + height / 2
        }
    }

    static func selfCheck() -> [String] {
        var fails: [String] = []
        typealias Case = (name: String, move: Move<Int>, index: Int, list: [Int?], order: [Int], groups: [Int?])
        func text(_ list: [Int?]) -> String { "[" + list.map { $0.map(String.init) ?? "-" }.joined(separator: ",") + "]" }

        // 1. The rules, with 9 the new group's key; then the edges.
        let n: Int? = nil
        let cases: [Case] = [
            ("newGroup in none", .newGroup, 1, [n, n], [0, 1], [n, 9]),
            ("newGroup in a group", .newGroup, 0, [1, 1], [0, 1], [1, 1]),
            ("into", .into(1), 3, [1, 1, n, n], [0, 1, 3, 2], [1, 1, 1, n]),
            ("into from above", .into(1), 0, [n, 1, 1], [1, 2, 0], [1, 1, 1]),
            ("into from another group", .into(2), 0, [1, 1, 2], [1, 2, 0], [1, 2, 2]),
            ("into its own group", .into(1), 0, [1, 1, n], [0, 1, 2], [1, 1, n]),
            ("into no such group", .into(5), 0, [n, 1], [0, 1], [n, 1]),
            ("with one in none", .with(0), 2, [n, n, n], [0, 2, 1], [9, 9, n]),
            ("with one in none, from above", .with(2), 0, [n, n, n], [1, 2, 0], [n, 9, 9]),
            ("with one in a group", .with(0), 2, [1, 1, n], [0, 1, 2], [1, 1, 1]),
            ("with one in a group below", .with(2), 0, [n, 1, 1], [1, 2, 0], [1, 1, 1]),
            ("with itself", .with(1), 1, [n, n], [0, 1], [n, n]),
            ("with one of its own group", .with(0), 1, [1, 1], [0, 1], [1, 1]),
            ("with no such place", .with(7), 0, [n, n], [0, 1], [n, n]),
            ("out", .out, 0, [1, 1, 1, n], [1, 2, 0, 3], [1, 1, n, n]),
            ("out of the group's last place", .out, 2, [1, 1, 1], [0, 1, 2], [1, 1, n]),
            ("out of a group of one", .out, 1, [n, 1, n], [0, 1, 2], [n, n, n]),
            ("out of a group of one at the top", .out, 0, [1, n], [0, 1], [n, n]),
            ("out in none", .out, 0, [n, 1], [0, 1], [n, 1]),
            ("up in none, over a group", .up, 3, [1, 1, 1, n], [3, 0, 1, 2], [n, 1, 1, 1]),
            ("down in none, over a group", .down, 0, [n, 1, 1], [1, 2, 0], [1, 1, n]),
            ("up in a group", .up, 1, [1, 1, n], [1, 0, 2], [1, 1, n]),
            ("down in a group", .down, 0, [1, 1, n], [1, 0, 2], [1, 1, n]),
            ("up at a group's top", .up, 1, [n, 1, 1], [0, 1, 2], [n, 1, 1]),
            ("down at a group's end", .down, 1, [1, 1, n], [0, 1, 2], [1, 1, n]),
            ("up in none, over one in none", .up, 1, [n, n, 1], [1, 0, 2], [n, n, 1]),
            ("up at the top", .up, 0, [n, n], [0, 1], [n, n]),
            ("down at the end", .down, 1, [n, n], [0, 1], [n, n]),
            ("groupUp", .groupUp, 2, [n, 1, 1], [1, 2, 0], [1, 1, n]),
            ("groupDown, over another group", .groupDown, 0, [1, 2, 2, n], [1, 2, 0, 3], [2, 2, 1, n]),
            ("groupUp at the top", .groupUp, 1, [1, 1, n], [0, 1, 2], [1, 1, n]),
            ("groupUp in none", .groupUp, 1, [n, n], [0, 1], [n, n]),
            ("a place not in the list", .up, 3, [n, n], [0, 1], [n, n]),
            ("drop below a row in a group", .drop(.workspace(0, indented: true), below: true), 2, [1, 1, n], [0, 2, 1], [1, 1, 1]),
            ("drop above a row in a group", .drop(.workspace(1, indented: true), below: false), 2, [1, 1, n], [0, 2, 1], [1, 1, 1]),
            ("drop below a row in none, out of a group", .drop(.workspace(2, indented: false), below: true), 0, [1, 1, n], [1, 2, 0], [1, n, n]),
            ("drop above a row in none", .drop(.workspace(0, indented: false), below: false), 2, [n, n, n], [2, 0, 1], [n, n, n]),
            ("drop on a header's upper half", .drop(.header(1), below: false), 3, [n, 1, 1, n], [0, 3, 1, 2], [n, n, 1, 1]),
            ("drop on a header's lower half", .drop(.header(1), below: true), 3, [n, 1, 1, n], [0, 3, 1, 2], [n, 1, 1, 1]),
            ("drop on the empty space", .drop(nil, below: false), 0, [1, 1, n], [1, 2, 0], [1, n, n]),
            ("drop on itself", .drop(.workspace(1, indented: true), below: true), 1, [1, 1], [0, 1], [1, 1]),
            ("drop on its own header's upper half", .drop(.header(0), below: false), 0, [1, 1, n], [0, 1, 2], [n, 1, n]),
            ("drop on a row not in the list", .drop(.workspace(5, indented: false), below: false), 0, [n, n], [0, 1], [n, n]),
            ("group dropped last", .dropGroup(nil, below: false), 1, [n, 1, 1, n], [0, 3, 1, 2], [n, n, 1, 1]),
            ("group dropped below a row in none", .dropGroup(.workspace(0, indented: false), below: true), 2, [n, n, 1, 1], [0, 2, 3, 1], [n, 1, 1, n]),
            ("group dropped above a row in none, by its last", .dropGroup(.workspace(0, indented: false), below: false), 2, [n, 1, 1], [1, 2, 0], [1, 1, n]),
            ("group dropped on another group's header", .dropGroup(.header(0), below: true), 2, [1, 1, 2, 2], [2, 3, 0, 1], [2, 2, 1, 1]),
            ("group dropped on its own header", .dropGroup(.header(1), below: false), 1, [n, 1, 1], [0, 1, 2], [n, 1, 1]),
            ("group dropped on a row in a group", .dropGroup(.workspace(2, indented: true), below: true), 0, [1, 1, 2, 2], [0, 1, 2, 3], [1, 1, 2, 2]),
            ("group dropped on a row of its own", .dropGroup(.workspace(0, indented: true), below: true), 1, [1, 1, n], [0, 1, 2], [1, 1, n]),
            ("a workspace in none dropped as a group", .dropGroup(nil, below: false), 0, [n, n], [0, 1], [n, n]),
        ]
        for c in cases {
            let got = apply(c.move, to: c.index, in: c.list, new: 9)
            if got.order != c.order || got.groups != c.groups {
                fails.append("\(c.name): \(text(c.list)) at \(c.index) gives order \(got.order) \(text(got.groups)), want \(c.order) \(text(c.groups))")
            }
        }

        // 2. Every valid list of up to 6 workspaces over the keys none, 1, 2 and 3, every place, every
        // move, a drop on every row and on the empty space: the order is a permutation and the result
        // valid; every workspace but the moved one keeps its group (a target in none gets the new
        // one); a move that only joins or leaves, or a drop, keeps the others in their order; a drop
        // lands where its row says. A group's drop keeps every group, moves only the moved one's
        // group (in its order) and lands it whole where its row says, or moves nothing.
        var lists: [[Int?]] = [[]]
        for _ in 0..<6 {
            lists += lists.filter { $0.count == lists.last!.count }.flatMap { list in [n, 1, 2, 3].map { list + [$0] } }
        }
        var moves = 0, broken: [String] = []
        for list in lists where !list.isEmpty && isValid(list) {
            let allMoves: [Move<Int>] = [.newGroup, .into(1), .into(2), .into(3), .out, .up, .down, .groupUp, .groupDown] + list.indices.map { .with($0) }
                + [.drop(nil, below: false), .dropGroup(nil, below: false)]
                + rows(list, folded: [], current: nil).flatMap { [Move<Int>.drop($0, below: false), .drop($0, below: true), .dropGroup($0, below: false), .dropGroup($0, below: true)] }
            for index in list.indices {
                for move in allMoves {
                    moves += 1
                    let (order, groups) = apply(move, to: index, in: list, new: 9)
                    let target: Int? = if case .with(let t) = move, t != index, list[t] == nil { t } else { nil }
                    let kept = order.indices.allSatisfy { at in order[at] == index || groups[at] == (order[at] == target ? 9 : list[order[at]]) }
                    let others = order.filter { $0 != index }
                    let joinsOrLeaves: Bool
                    switch move { case .newGroup, .into, .with, .out, .drop: joinsOrLeaves = true; default: joinsOrLeaves = false }
                    // A drop: last in none on the empty space; on a row just below or above its
                    // workspace, in its group; on a header just above the group's first workspace
                    // (but itself), in the group on the lower half and in none on the upper.
                    var lands = true
                    if case .drop(let row, let below) = move, let at = order.firstIndex(of: index) {
                        let neighbour = { (i: Int) in order.indices.contains(i) ? order[i] : nil }
                        let unmoved = order == Array(list.indices)
                        switch row {
                        case nil: lands = at == order.count - 1 && groups[at] == nil
                        case .workspace(let t, _)?: lands = t == index ? unmoved && groups == list : neighbour(below ? at - 1 : at + 1) == t && groups[at] == list[t]
                        case .header(let n)?:
                            let first = list.indices.first { $0 != index && list[$0] == list[n] }
                            lands = groups[at] == (below ? list[n] : nil) && (first.map { neighbour(at + 1) == $0 } ?? unmoved)
                        }
                    }
                    if case .dropGroup(let row, let below) = move {
                        let key = list[index], unmoved = order == Array(list.indices) && groups == list
                        let members = order.indices.filter { key != nil && list[order[$0]] == key }.map { order[$0] }
                        let top = members.first.flatMap { order.firstIndex(of: $0) } ?? 0, end = members.last.flatMap { order.firstIndex(of: $0) } ?? 0
                        let neighbour = { (i: Int) in order.indices.contains(i) ? order[i] : nil }
                        if key == nil { lands = unmoved }
                        else {
                            switch row {
                            case nil: lands = end == order.count - 1
                            case .workspace(let t, _)? where list[t] == nil: lands = below ? neighbour(top - 1) == t : neighbour(end + 1) == t
                            case .header(let h)? where list[h] != key: lands = neighbour(end + 1) == h
                            default: lands = unmoved
                            }
                        }
                        let others = order.filter { key == nil || list[$0] != key }
                        lands = lands && groups == order.map { list[$0] } && others == others.sorted() && members == members.sorted()
                    }
                    if order.sorted() != Array(list.indices) || groups.count != list.count || !isValid(groups) || !kept
                        || (joinsOrLeaves && others != others.sorted()) || !lands {
                        broken.append("\(move) at \(index) of \(text(list)) gives \(order) \(text(groups))")
                    }
                }
            }
        }
        if !broken.isEmpty { fails.append("\(broken.count) of \(moves) moves break a rule, as \(broken.prefix(3).joined(separator: "; "))") }

        // 3. Numbers in list order, by runs: a key met again after another unit is a new group.
        if numbered([n, 5, 5, n, 5, 2]) != [n, 0, 0, n, 1, 2] { fails.append("numbered gives \(text(numbered([n, 5, 5, n, 5, 2])))") }
        if runs([0, 0, n, 0]) != [0..<2, 2..<3, 3..<4] || runs([n, n, 1]) != [0..<1, 1..<2, 2..<3] || runs([Int?]()) != [] || isValid([1, n, 1]) || !isValid([1, 1, n, 2]) {
            fails.append("runs of [0,0,-,0] are \(runs([0, 0, n, 0])), of [-,-,1] \(runs([n, n, 1])); [1,-,1] valid=\(isValid([1, n, 1]))")
        }

        // 4. Rows: a header above each group; a folded group shows only the workspace on screen.
        let fiveRows = rows([n, 1, 1, n, 2], folded: [1], current: 2)
        if fiveRows != [.workspace(0, indented: false), .header(1), .workspace(2, indented: true), .workspace(3, indented: false), .header(4), .workspace(4, indented: true)]
            || rows([n, 1, 1, n, 2], folded: [1], current: 0).filter({ $0 == .header(1) || $0 == .workspace(1, indented: true) || $0 == .workspace(2, indented: true) }) != [.header(1)]
            || rows([n, 1, 1], folded: [], current: nil) != [.workspace(0, indented: false), .header(1), .workspace(1, indented: true), .workspace(2, indented: true)]
            || !rows([Int?](), folded: [], current: nil).isEmpty {
            fails.append("rows of [-,1,1,-,2] with 1 folded and 2 on screen are \(fiveRows)")
        }
        // A lingering one keeps its row in a folded group while the one on screen is outside it; with
        // the one on screen in that group, or the group open, or loose, it changes nothing.
        let left = rows([n, 1, 1, n], folded: [1], current: 3, lingering: 2), within = rows([n, 1, 1, n], folded: [1], current: 1, lingering: 2)
        if left != [.workspace(0, indented: false), .header(1), .workspace(2, indented: true), .workspace(3, indented: false)]
            || within != rows([n, 1, 1, n], folded: [1], current: 1) || rows([n, 1, 1, n], folded: [], current: 3, lingering: 2) != rows([n, 1, 1, n], folded: [], current: 3)
            || rows([n, 1, 1, n], folded: [1], current: 1, lingering: 0) != rows([n, 1, 1, n], folded: [1], current: 1)
            || rows([n, 1, 1, n], folded: [1], current: 3, lingering: 9) != rows([n, 1, 1, n], folded: [1], current: 3) {
            fails.append("rows of [-,1,1,-] with 1 folded and 2 lingering are \(left) with 3 on screen, \(within) with 1")
        }

        // 5. Where each row's middle is (what the clicks and the name field use).
        let loose = centers([.workspace(0, indented: false), .workspace(1, indented: false), .workspace(2, indented: false)], top: 34, row: 52, header: 28, spacing: 6)
        let grouped = centers([.header(0), .workspace(0, indented: true), .workspace(1, indented: true), .workspace(2, indented: false)], top: 34, row: 52, header: 28, spacing: 6)
        if loose != [60, 118, 176] || grouped != [48, 94, 152, 210] { fails.append("row middles are \(loose) and \(grouped)") }
        return fails
    }
}
