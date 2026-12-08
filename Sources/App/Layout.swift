import CoreGraphics // the placement of a saved window (CGRect)
import Foundation

/// What is kept between launches: the arrangement, and for a local tab that ran Claude Code or
/// Codex that session's id and folders (`SavedTab.ai`). No process, no scrollback and no command
/// line is saved. Restoring starts fresh shells in the saved folders, and types the command that
/// resumes a tab's session at its prompt; nothing is ever run again.
struct SavedLayout: Codable, Equatable {
    var version = 1
    /// Window 1's workspaces: all that a build without several windows reads.
    var workspaces: [SavedWorkspace]
    /// Index of the workspace that was on screen in window 1.
    var current = 0
    // Several windows. Optional, so a file without them reads as one window, and one window
    // writes only `frame` (and its default layout, when it has one) beside the keys an older build
    // wrote. The version stays 1: an older build opens window 1 from such a file and ignores the
    // rest (it moves a file of any other version aside).
    /// Window 1's `NSWindow.frameDescriptor`; nil = its "main" autosave.
    var frame: String?
    /// Windows 2…n; nil = one window.
    var otherWindows: [SavedWindow]?
    /// The window that was in front, counting window 1 as 0 (`frontIndex`).
    var frontWindow: Int?
    /// The layout new workspaces in window 1 open in; nil = none set. Optional and last, as the
    /// window fields above, and decoded in an extension.
    var newWorkspaceLayout: PaneLayout?
}

struct SavedWindow: Codable, Equatable {
    var frame: String?
    var workspaces: [SavedWorkspace]
    var current: Int
    /// The same for this window.
    var newWorkspaceLayout: PaneLayout?
}

struct SavedWorkspace: Codable, Equatable {
    var name: String
    /// Where the workspace's new terminals start.
    var directory: String?
    var root: SavedNode
    /// Which pane group had the keyboard, counting the groups in reading order.
    var focusedGroup = 0
    // The sidebar's colour and group. Optional and last, so a file without them reads as before, a
    // workspace without them writes no new key, and the memberwise initialiser still fits.
    var color: WorkspaceColor?
    var sidebarGroup: SavedSidebarGroup?
}

/// The sidebar group a saved workspace is listed under. Each workspace of a group carries the same
/// one: a group is a run of neighbouring workspaces with the same `id`, and the first one's name,
/// colour and fold are the group's.
struct SavedSidebarGroup: Codable, Equatable {
    /// The group's number in its window, from 0 in list order (`SidebarOrder.numbered`). It only
    /// tells two neighbouring groups apart.
    var id: Int
    var name: String
    var color: WorkspaceColor?
    /// Written only as `true` (folded); absent = open.
    var collapsed: Bool?
}

/// A workspace's colour in the sidebar, by name: the same colour under every theme (its values are
/// `rgb(dark:)`, AppThemes.swift).
enum WorkspaceColor: String, Codable, CaseIterable, Sendable { case red, green, blue, purple, pink }

extension SavedWorkspace {
    /// As the synthesized one, except that a `color` or a `sidebarGroup` this version can't read (a
    /// name a later version added, a number, a group without its id or name) drops only itself,
    /// never the workspace or the whole file. In an extension, so the memberwise initialiser stays.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        directory = try c.decodeIfPresent(String.self, forKey: .directory)
        root = try c.decode(SavedNode.self, forKey: .root)
        focusedGroup = try c.decode(Int.self, forKey: .focusedGroup) // required, as the synthesized one has it
        color = try? c.decodeIfPresent(WorkspaceColor.self, forKey: .color)
        sidebarGroup = try? c.decodeIfPresent(SavedSidebarGroup.self, forKey: .sidebarGroup)
    }
}

extension SavedSidebarGroup {
    /// A colour this version can't read leaves the group without one, a fold it can't read leaves
    /// it open; without a readable id or a name that is more than spaces there is no group (a
    /// rename can't leave one either). In an extension, so the memberwise initialiser stays.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        let name = try c.decode(String.self, forKey: .name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw DecodingError.dataCorruptedError(forKey: .name, in: c, debugDescription: "a group name of only spaces") }
        self.name = name
        color = try? c.decodeIfPresent(WorkspaceColor.self, forKey: .color)
        collapsed = try? c.decodeIfPresent(Bool.self, forKey: .collapsed)
    }
}

indirect enum SavedNode: Codable, Equatable {
    case group(tabs: [SavedTab], selected: Int)
    /// `vertical` = side by side. `ratio` = the first side's share.
    case split(vertical: Bool, ratio: Double, first: SavedNode, second: SavedNode)
}

/// A workspace's split tree without its contents: panes and how they are split, never a folder, a
/// name, a tab or a command. A window's default for its new workspaces, and a New Workspace preset.
/// Saved in `SavedNode`'s scheme: `{"pane":{}}`, `{"split":{"first":…,"ratio":…,"second":…,"vertical":…}}`.
indirect enum PaneLayout: Codable, Equatable, Sendable {
    case pane
    /// `vertical` = side by side. `ratio` = the first side's share, as in `SavedNode`.
    case split(vertical: Bool, ratio: Double, first: PaneLayout, second: PaneLayout)
}

extension PaneLayout {
    /// The shape of a saved split tree (`WorkspaceController.saved.root` for a live one): every pane
    /// group is a pane, every split keeps its side and its ratio. Nothing else comes along.
    init(_ node: SavedNode) {
        switch node {
        case .group: self = .pane
        case .split(let vertical, let ratio, let first, let second):
            self = .split(vertical: vertical, ratio: ratio, first: PaneLayout(first), second: PaneLayout(second))
        }
    }

    /// The shape as a saved tree for `WorkspaceController(layout:)`: one tab in each pane, with no
    /// name, folder, host or AI session, so each starts a shell in the workspace's folder and
    /// nothing is typed.
    var root: SavedNode {
        switch self {
        case .pane: .group(tabs: [SavedTab()], selected: 0)
        case .split(let vertical, let ratio, let first, let second): .split(vertical: vertical, ratio: ratio, first: first.root, second: second.root)
        }
    }

    /// One pane, Side by side, Stacked, Main and two, Grid of four; the halves even. One more is one line.
    static let presets: [(name: String, layout: PaneLayout)] = {
        let two = { (vertical: Bool) in PaneLayout.split(vertical: vertical, ratio: 0.5, first: .pane, second: .pane) }
        return [("One pane", .pane), ("Side by side", two(true)), ("Stacked", two(false)),
                ("Main and two", .split(vertical: true, ratio: 0.5, first: .pane, second: two(false))),
                ("Grid of four", .split(vertical: true, ratio: 0.5, first: two(false), second: two(false)))]
    }()

    /// Where the panes lie in `area`, in reading order (as `SplitNode.groups` counts them), y
    /// going down. The first side of a split gets its share of the room beside `gap`, rounded, as
    /// `SplitContainer` lays its two sides out (`gap` = its divider), with the ratio kept within
    /// 0.05…0.95 as `restore` keeps it. It draws the chooser's tiles, and says where the panes of a
    /// workspace opened in this layout are.
    func rects(in area: CGRect, gap: CGFloat = 0) -> [CGRect] {
        guard case .split(let vertical, let ratio, let first, let second) = self else { return [area] }
        let room = (vertical ? area.width : area.height) - gap
        let a = (room * CGFloat(min(max(ratio, 0.05), 0.95))).rounded()
        let (one, two) = vertical
            ? (CGRect(x: area.minX, y: area.minY, width: a, height: area.height), CGRect(x: area.minX + a + gap, y: area.minY, width: room - a, height: area.height))
            : (CGRect(x: area.minX, y: area.minY, width: area.width, height: a), CGRect(x: area.minX, y: area.minY + a + gap, width: area.width, height: room - a))
        return first.rects(in: one, gap: gap) + second.rects(in: two, gap: gap)
    }

    /// What the layout chooser offers: the presets; then the window's default when it is none of
    /// them ("Copied layout"); then the shape of the workspace on screen (`current`) when it is
    /// none of those ("Like “its name”"; one pane always is one of them).
    static func choices(default d: PaneLayout?, current: PaneLayout, currentName: String) -> [(name: String, layout: PaneLayout)] {
        var out = presets
        if let d, !out.contains(where: { $0.layout == d }) { out.append(("Copied layout", d)) }
        if !out.contains(where: { $0.layout == current }) { out.append(("Like “\(currentName)”", current)) }
        return out
    }
}

/// The layout chooser's state and its rule, as a value: which entry is picked, whether "Use as
/// default for this window" is ticked, and what the window's default is after Open.
struct LayoutChoice {
    let entries: [(name: String, layout: PaneLayout)]
    /// The window's default as the chooser opened, by its entry; nil = none. Only Open changes the default.
    let defaultIndex: Int?
    private(set) var selected: Int
    /// The box. A new pick resets it to whether that entry is the default.
    var ticked: Bool

    /// Opens on the default with the box ticked; on the first entry, unticked, without one.
    init(entries: [(name: String, layout: PaneLayout)], default d: PaneLayout?) {
        self.entries = entries
        defaultIndex = d.flatMap { d in entries.firstIndex { $0.layout == d } }
        selected = defaultIndex ?? 0
        ticked = defaultIndex != nil
    }

    /// Picks the entry at `i`, or the nearest end. Picking the one already picked keeps the box as it is.
    mutating func pick(_ i: Int) {
        let i = min(max(i, 0), entries.count - 1)
        if i != selected { selected = i; ticked = i == defaultIndex }
    }
    /// The arrows: the pick stops at each end.
    mutating func move(_ by: Int) { pick(selected + by) }

    /// The layout Open opens.
    var opened: PaneLayout { entries[selected].layout }
    /// The window's default after Open: the pick when the box is ticked; none when the default's
    /// own box was unticked; otherwise as it was.
    // ponytail: the default is cleared from the chooser, which opens a workspace too; add a Clear
    // Default Layout item if clearing alone is wanted.
    var newDefault: PaneLayout? { ticked ? opened : selected == defaultIndex ? nil : defaultIndex.map { entries[$0].layout } }
}

extension SavedLayout {
    /// Every window, window 1 first.
    var windows: [SavedWindow] {
        [SavedWindow(frame: frame, workspaces: workspaces, current: current, newWorkspaceLayout: newWorkspaceLayout)] + (otherWindows ?? [])
    }

    /// How many terminals the arrangement holds, in every window.
    var tabCount: Int { windows.reduce(0) { $0 + $1.workspaces.reduce(0) { $0 + $1.root.tabCount } } }

    /// The index in `windows` of the one to put in front: window 1 when none is saved or the
    /// saved one is not there.
    var frontIndex: Int { frontWindow.flatMap { windows.indices.contains($0) ? $0 : nil } ?? 0 }

    /// Where a window saved as `descriptor` (`NSWindow.frameDescriptor`: "x y w h", then its
    /// screen's) goes on the displays there are now (`screens`, their visible frames): on the one it
    /// overlaps most, else the first, moved and shrunk to lie inside it. A display whose Dock or
    /// size changed keeps its window, and one that is gone gives its window to another. nil, for a
    /// file that is damaged or edited by hand, when the rectangle is not four finite numbers at
    /// least `minSize` (AppKit refuses a frame that is not a number).
    static func placement(_ descriptor: String, minSize: CGSize, screens: [CGRect]) -> CGRect? {
        let n = descriptor.split(separator: " ").prefix(4).compactMap { Double($0) }
        guard n.count == 4, n.allSatisfy(\.isFinite), n[2] >= minSize.width, n[3] >= minSize.height else { return nil }
        let r = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
        let area = { (s: CGRect) in s.intersection(r).isNull ? 0 : s.intersection(r).width * s.intersection(r).height }
        guard let s = screens.max(by: { area($0) < area($1) }).flatMap({ area($0) > 0 ? $0 : screens.first }) else { return nil }
        let w = min(r.width, s.width), h = min(r.height, s.height)
        return CGRect(x: min(max(r.minX, s.minX), s.maxX - w), y: min(max(r.minY, s.minY), s.maxY - h), width: w, height: h)
    }
}

extension SavedNode {
    /// The hosts of the remote tabs in this part of the arrangement.
    var remoteHosts: [String] {
        switch self {
        case .group(let tabs, _): tabs.compactMap(\.ssh)
        case .split(_, _, let first, let second): first.remoteHosts + second.remoteHosts
        }
    }

    var tabCount: Int {
        switch self {
        case .group(let tabs, _): tabs.count
        case .split(_, _, let first, let second): first.tabCount + second.tabCount
        }
    }
}

struct SavedTab: Codable, Equatable {
    /// A name the user typed. A title set by the shell or a program is not kept.
    var title: String?
    /// The folder the shell was last in, when shell integration reported one.
    var directory: String?
    /// The host of a remote tab. Only the name: passwords and keys never pass through the app.
    var ssh: String?
    /// The Claude Code or Codex session a local tab had (AIResume.swift).
    var ai: SavedAISession?
}

extension SavedTab {
    /// As the synthesized one, except that an `ai` this version can't read (a future tool, a
    /// changed shape) drops only itself, never the tab or the whole file. In an extension, so the
    /// memberwise and empty initialisers stay.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        directory = try c.decodeIfPresent(String.self, forKey: .directory)
        ssh = try c.decodeIfPresent(String.self, forKey: .ssh)
        ai = try? c.decodeIfPresent(SavedAISession.self, forKey: .ai)
    }
}

// The first hand-written decoders of the two window records. As the synthesized ones (`version` and
// `current` are required there too), except that a `newWorkspaceLayout` this version can't read (a
// shape a later version added, a damaged value) leaves only that window without a default, never
// moves the file aside. In extensions, so the memberwise initialisers stay.
// ponytail: a ratio out of range is kept as read and clamped where a workspace opens in it
// (`restore`); clamp here if hand-edited files ever matter.
extension SavedLayout {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        workspaces = try c.decode([SavedWorkspace].self, forKey: .workspaces)
        current = try c.decode(Int.self, forKey: .current)
        frame = try c.decodeIfPresent(String.self, forKey: .frame)
        otherWindows = try c.decodeIfPresent([SavedWindow].self, forKey: .otherWindows)
        frontWindow = try c.decodeIfPresent(Int.self, forKey: .frontWindow)
        newWorkspaceLayout = try? c.decodeIfPresent(PaneLayout.self, forKey: .newWorkspaceLayout)
    }
}

extension SavedWindow {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frame = try c.decodeIfPresent(String.self, forKey: .frame)
        workspaces = try c.decode([SavedWorkspace].self, forKey: .workspaces)
        current = try c.decode(Int.self, forKey: .current)
        newWorkspaceLayout = try? c.decodeIfPresent(PaneLayout.self, forKey: .newWorkspaceLayout)
    }
}

/// The restored item a saved index points at. The index counts saved entries, so an entry that
/// could not be restored (nil here) keeps its place and does not shift the ones after it.
func restoredItem<T>(_ items: [T?], at index: Int) -> T? {
    items.indices.contains(index) ? items[index] : nil
}

enum LayoutFile {
    /// nil on a first launch, and for a file this version can't open or read. Such a file is moved
    /// aside (`<name>.unreadable`) instead of being overwritten by the next save.
    static func load(_ url: URL) -> SavedLayout? {
        // Only a missing file is a first launch. One that is there but can't be opened or
        // understood is kept, or the next save would replace it.
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let data = boundedFile(at: url.path, limit: largestOwnFile), let layout = try? JSONDecoder().decode(SavedLayout.self, from: data),
           layout.version == 1 { return layout }
        let aside = url.appendingPathExtension("unreadable")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        NSLog("[Termspace] could not read the saved layout; kept it as %@ and started fresh", aside.path)
        return nil
    }

    /// Some saved terminals could not start (a passing failure: no PTY, no renderer). The next
    /// save holds only what did start, so the file is first copied beside itself exactly as it
    /// was read (`<name>.before-partial-restore-<time>`). Every such launch gets its own copy, so
    /// no rule has to judge which one is the better; the five newest stay. `restoredTabs` counts
    /// the saved terminals that started, not the fresh ones opened in their place.
    /// Returns the copy, or nil when none was needed or it could not be made.
    @discardableResult
    static func keepCopyIfPartlyRestored(_ loaded: SavedLayout, restoredTabs: Int, file: URL, now: Date = Date()) -> URL? {
        guard restoredTabs < loaded.tabCount else { return nil }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(identifier: "UTC") // names must sort by time whatever the clock's zone
        stamp.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let folder = file.deletingLastPathComponent(), prefix = file.lastPathComponent + ".before-partial-restore-"
        let copy = folder.appendingPathComponent(prefix + stamp.string(from: now))
        do {
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: file, to: copy)
        } catch {
            NSLog("[Termspace] %d of %d saved terminals could not start, and the arrangement could not be copied aside: %@",
                  loaded.tabCount - restoredTabs, loaded.tabCount, "\(error)")
            return nil
        }
        let copies = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(prefix) }.sorted()
        for old in copies.dropLast(5) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
        NSLog("[Termspace] %d of %d saved terminals could not start; the arrangement as it was is kept as %@",
              loaded.tabCount - restoredTabs, loaded.tabCount, copy.path)
        return copy
    }

    /// The bytes `save` writes. The app compares them with the last ones written, so an unchanged
    /// arrangement (a shell reports its folder at every prompt) costs no write.
    static func encode(_ layout: SavedLayout) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(layout)
    }

    /// Writes the arrangement whole (see `writeWhole`). Returns why it could not, nil once it is
    /// on disk. After a failure the file holds what was written before.
    @discardableResult
    static func save(_ layout: SavedLayout, to url: URL) -> Error? {
        guard let data = encode(layout) else { return CocoaError(.coderInvalidValue) }
        return write(data, to: url)
    }

    /// `save` for bytes from `encode`.
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Error? {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeWhole(data, to: url)
            return nil
        } catch {
            NSLog("[Termspace] could not save the layout: %@", "\(error)")
            return error
        }
    }

    /// When the file was last written; nil when there is none.
    static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// `load`, and what it found, for the launch notice. The file's date is read first: `load`
    /// moves a file it can't read aside, which would then look like no file at all.
    static func loadWithNotice(_ url: URL) -> (layout: SavedLayout?, found: LaunchNotice.Layout) {
        let written = modified(url)
        let layout = load(url)
        return (layout, layout != nil ? .restored(savedAt: written ?? Date()) : written != nil ? .unreadable : .none)
    }
}

/// A file that is there while the app runs: written at launch, removed as the very last step of a
/// clean quit. Found at the next launch, it means the last run never got that far (a crash, Force
/// Quit, a hang, a kernel panic or a power cut). `running.unsaved`, written beside it and removed
/// only once a quit's save is on disk, found alone means that it quit but its last save failed.
/// They say nothing more than that. A file of its own,
/// not `instance.lock`: that one is not taken in test runs, and every older version left its
/// process id in it, so the first launch after an update would wrongly say so.
enum LaunchMarker {
    enum LastRun { case clean, unsaved, unclean }
    static func url(in folder: URL) -> URL { folder.appendingPathComponent("running") }
    static func unsavedURL(in folder: URL) -> URL { folder.appendingPathComponent("running.unsaved") }

    /// How the last run ended. Then this run's markers are written (one left unsaved is kept as it
    /// is). If that fails, the next launch just cannot tell how this one ended.
    static func began(in folder: URL) -> LastRun {
        let file = url(in: folder), unsaved = unsavedURL(in: folder), fm = FileManager.default
        let last: LastRun = fm.fileExists(atPath: file.path) ? .unclean : fm.fileExists(atPath: unsaved.path) ? .unsaved : .clean
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? writeWhole(Data("\(getpid()) \(ISO8601DateFormatter().string(from: Date()))\n".utf8), to: file)
        _ = fm.fileExists(atPath: unsaved.path) || fm.createFile(atPath: unsaved.path, contents: nil)
        return last
    }

    /// The last step of a quit. It only removes: on a full disk, the likely cause of a failed
    /// save, a write or even a rename fails (ENOSPC, tried on a filled APFS image) but a removal
    /// works. When the arrangement is not on disk (`saved` false), `running.unsaved` stays.
    static func ended(in folder: URL, saved: Bool = true) {
        unlink(url(in: folder).path)
        if saved { unlink(unsavedURL(in: folder).path) }
    }

    /// Before an exit that shows its own message (`fatal`): leaves for the next launch what this
    /// one's `began` found, as it found it.
    static func putBack(_ last: LastRun, in folder: URL) {
        switch last {
        case .clean: ended(in: folder)
        case .unsaved: ended(in: folder, saved: false)
        case .unclean: break // the marker written at launch says the same
        }
    }
}

/// What the app says, as a toast, about how the last run ended and about a save that failed.
enum LaunchNotice {
    /// What the launch found of the saved arrangement.
    enum Layout: Equatable { case restored(savedAt: Date), none, unreadable }

    /// nil: nothing to say (a clean quit, and the arrangement came back or there was none).
    /// `restored` of `saved`: the tabs that opened again, of those in the file. Each text fits the
    /// 3 lines of an app notice's toast (checked in the self-test, `ToastView.fits`).
    static func text(lastRun: LaunchMarker.LastRun, layout: Layout, restored: Int, of saved: Int, now: Date, locale: Locale = .current) -> (title: String, body: String)? {
        let title = switch lastRun {
        case .unclean: "Termspace quit unexpectedly"
        case .unsaved: "Couldn't save at quit"
        case .clean: "Couldn't read workspaces"
        }
        switch layout {
        case .unreadable:
            return (title, "The file is kept as layouts.json.unreadable. Termspace started with one new workspace.")
        case .restored(let savedAt) where lastRun != .clean:
            // "at 21:43" today, "on Dec 31 at 11:58 PM" or "on 11/11/2025" before.
            let at = (Calendar.current.isDate(savedAt, inSameDayAs: now) ? "at " : "on ") + time(savedAt, now: now, locale: locale)
            if restored == 0, saved > 0 { return (title, "The tabs saved \(at) could not open, so these are new tabs.") }
            let back = restored < saved ? "\(restored) of \(saved) tabs are" : "Your workspaces are"
            return (title, "\(back) back as saved \(at). Running programs were not restarted.")
        case .none where lastRun != .clean:
            return (title, "Nothing had been saved yet, so this is a fresh start.")
        default:
            return nil
        }
    }

    /// A save of the arrangement failed (a full disk). `savedAt`: the file still on disk.
    static func saveFailed(_ error: Error, savedAt: Date?, now: Date, locale: Locale = .current) -> (title: String, body: String) {
        // The POSIX reason, also from under a Cocoa error (createDirectory's): that one's own text
        // is a sentence naming whole folders, too long for the toast. The log has all of it.
        let ns = error as NSError
        let posix = [ns, ns.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }.first { $0.domain == NSPOSIXErrorDomain }
        let reason = posix.map { String(cString: strerror(Int32($0.code))) } ?? "The file could not be written"
        // "retrying": with "trying again" an earlier day's date at some times (20:08) needs a fourth line.
        let next = savedAt.map { " Kept the save from \(time($0, now: now, locale: locale)); retrying at the next change." } ?? " Trying again at the next change."
        return ("Couldn't save workspaces", "\(reason).\(next)")
    }

    /// The time alone for today, the day and time before ("Dec 31 at 11:58 PM", also across New
    /// Year), the numeric date for a save over ~10 months old ("11/11/2025"; a named month is too long in some locales). Date, year and time
    /// together at some times need a fourth line in a toast in some locales ("Jan 9, 2026 at 12:08 AM").
    static func time(_ date: Date, now: Date, locale: Locale = .current) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)) }
        if now.timeIntervalSince(date) > 300 * 86_400 { return date.formatted(Date.FormatStyle(date: .numeric, time: .omitted, locale: locale)) }
        return date.formatted(Date.FormatStyle(locale: locale).month(.abbreviated).day().hour().minute())
    }
}

/// The quit Apple event macOS sends every app at a restart, a shut down or a log out (a macOS
/// update's restart too). ⌘Q sends no event at all, and `osascript … quit` one without a reason.
enum QuitEvent {
    /// The reason ('why?') in a quit event, as its four characters; nil for any other event or a
    /// quit without one. Read as an attribute or a parameter: which one loginwindow uses is not
    /// checked yet (the app logs what it got).
    static func reason(_ event: NSAppleEventDescriptor?) -> String? {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let why = event.attributeDescriptor(forKeyword: kAEQuitReason) ?? event.paramDescriptor(forKeyword: kAEQuitReason) else { return nil }
        let code = why.enumCodeValue != 0 ? why.enumCodeValue : why.typeCodeValue
        return String(bytes: withUnsafeBytes(of: code.bigEndian) { Array($0) }, encoding: .macOSRoman)
    }

    /// A restart, a shut down or a log out: a question then would hold the Mac up until someone
    /// answers it. All six reasons for those count ('rest', 'shut', 'rlgo', and 'logo', 'rrst',
    /// 'rsdn' as other apps also handle them), since which loginwindow sends is not checked yet.
    /// A quit-all ('quia') still asks; it is not only sent at a restart.
    static func isSessionEnd(_ event: NSAppleEventDescriptor?) -> Bool {
        ["rest", "shut", "rlgo", "logo", "rrst", "rsdn"].contains(reason(event) ?? "")
    }

    /// A quit event as macOS would send it (for the self-test). nil target: not addressed to anyone.
    static func make(reason: OSType?, asAttribute: Bool = false, eventID: AEEventID = kAEQuitApplication,
                     target: NSAppleEventDescriptor? = nil) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: eventID, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let reason {
            let why = NSAppleEventDescriptor(enumCode: reason)
            if asAttribute { event.setAttribute(why, forKeyword: kAEQuitReason) } else { event.setParam(why, forKeyword: kAEQuitReason) }
        }
        return event
    }
}

/// Which of the app's windows a menu command or a shortcut acts on. Pure, so the rule is checked
/// without windows: a `Candidate` is any AppKit window, a `Window` one of ours.
enum WindowRouting {
    /// The key window, else the main window, else the window the key event was posted to (the only
    /// one known while the app is not active, as in a test run), each taken as the window of ours
    /// it belongs to (`owner`); else the one used last. A window that belongs to none of ours
    /// (Settings, the colour panel) is passed over for the next.
    static func front<Candidate, Window>(key: Candidate?, main: Candidate?, event: Candidate?, last: Window,
                                         owner: (Candidate) -> Window?) -> Window {
        for case let candidate? in [key, main, event] { if let window = owner(candidate) { return window } }
        return last
    }

    /// The window of ours that a window belongs to: itself, or for a sheet or the palette the
    /// window it hangs from (`parent`: a sheet's `sheetParent`, a child panel's `parent`), followed
    /// up. nil when it hangs from none of ours. AppKit's parents never loop.
    static func owner<Candidate, Window>(of candidate: Candidate, parent: (Candidate) -> Candidate?,
                                         ours: (Candidate) -> Window?) -> Window? {
        var next: Candidate? = candidate
        while let window = next {
            if let own = ours(window) { return own }
            next = parent(window)
        }
        return nil
    }

    /// The rule above, and `WindowMenu.title`, on windows named by numbers: 1 and 2 are ours,
    /// 11 is a sheet on 1, 12 the palette of 2, 21 a sheet on that sheet, 99 Settings.
    static func selfCheck() -> [String] {
        let parents = [11: 1, 12: 2, 21: 11]
        let owner = { (window: Int) in Self.owner(of: window, parent: { parents[$0] }, ours: { [1, 2].contains($0) ? $0 : nil }) }
        // Each case offers a different window at every step, so taking them in another order fails.
        let cases: [(String, Int?, Int?, Int?, Int, Int)] = [
            ("the key window", 2, 1, 1, 1, 2),
            ("no key window: the main one", nil, 1, 2, 2, 1),
            ("no key or main window: the event's", nil, nil, 2, 1, 2),
            ("nothing: the last one", nil, nil, nil, 2, 2),
            ("the event window is a sheet on 1", nil, nil, 11, 2, 1),
            ("the event window is the palette of 2", nil, nil, 12, 1, 2),
            ("the event window is a sheet on a sheet on 1", nil, nil, 21, 2, 1),
            ("the event window is Settings", nil, nil, 99, 2, 2),
            ("the key window is Settings: the main one", 99, 2, 1, 1, 2),
            ("the key window is a sheet on 1", 11, 2, 2, 2, 1),
            ("the main window is Settings: the event's", nil, 99, 1, 2, 1),
            ("the main window is a sheet on 1", nil, 11, 2, 2, 1),
        ]
        var fails = cases.compactMap { name, key, main, event, last, want in
            let got = front(key: key, main: main, event: event, last: last, owner: owner)
            return got == want ? nil : "routing, \(name): window \(got), want \(want)"
        }
        for (index, want) in [(0, "1 · example-v2"), (2, "3 · example-v2")] {
            let title = WindowMenu.title(index: index, workspace: "example-v2")
            if title != want { fails.append("the Window menu names window \(index + 1) \(title)") }
        }
        return fails
    }
}

enum WindowMenu {
    /// A window's item in the Window menu: its place in the menu, from 1, and the workspace on
    /// screen in it.
    static func title(index: Int, workspace: String) -> String { "\(index + 1) · \(workspace)" }
}

extension SavedLayout {
    /// The several-windows fields: a file as an older build wrote it reads as one window and is
    /// written back the same, several windows read back equal and are counted whole, an older build
    /// reads window 1 of them, and a front window that is not there gives window 1. A workspace's
    /// colour and sidebar group are written only when it has one, a value this build can't read
    /// drops only itself, and an older build still reads a file with colours and groups. A
    /// window's default layout for new workspaces is the same: written only when there is one,
    /// read back per window, dropped alone when it can't be read, and older builds read the file;
    /// a split tree copied as a layout keeps only its shape.
    static func selfCheck() -> [String] {
        var fails: [String] = []
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func json(_ layout: SavedLayout?) -> String { layout.flatMap { try? encoder.encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "nil" }
        func read(_ data: Data?) -> SavedLayout? { data.flatMap { try? decoder.decode(SavedLayout.self, from: $0) } }

        // 1. A file exactly as 0.4.0 wrote it (its `LayoutFile.save`, run on this layout): one window,
        // which today's `LayoutFile.encode` writes back byte for byte, so no new key reaches it.
        let older = #"""
        {
          "current" : 1,
          "version" : 1,
          "workspaces" : [
            {
              "focusedGroup" : 1,
              "name" : "a",
              "root" : {
                "split" : {
                  "first" : {
                    "group" : {
                      "selected" : 1,
                      "tabs" : [
                        {
                          "directory" : "\/tmp",
                          "title" : "t"
                        },
                        {

                        }
                      ]
                    }
                  },
                  "ratio" : 0.5,
                  "second" : {
                    "group" : {
                      "selected" : 0,
                      "tabs" : [
                        {

                        }
                      ]
                    }
                  },
                  "vertical" : true
                }
              }
            },
            {
              "directory" : "\/tmp",
              "focusedGroup" : 0,
              "name" : "b",
              "root" : {
                "group" : {
                  "selected" : 0,
                  "tabs" : [
                    {

                    }
                  ]
                }
              }
            }
          ]
        }
        """#
        let one = read(Data(older.utf8))
        if one?.windows.count != 1 || one?.otherWindows != nil || one?.windows[0].frame != nil || one?.windows[0].current != 1
            || one?.windows[0].workspaces.map(\.name) != ["a", "b"] || one?.tabCount != 4 || one.flatMap(LayoutFile.encode) != Data(older.utf8) {
            fails.append("a file without windows reads as \(one?.windows.count ?? 0) windows (other \(String(describing: one?.otherWindows))), written back as \(json(one))")
        }

        // 2. Three windows, each with its own frame (or none), workspaces and workspace on screen.
        func workspace(_ name: String, tabs: Int) -> SavedWorkspace {
            SavedWorkspace(name: name, root: .group(tabs: Array(repeating: SavedTab(title: name), count: tabs), selected: 0))
        }
        let (a, b, c, d) = (workspace("a", tabs: 1), workspace("b", tabs: 2), workspace("c", tabs: 2), workspace("d", tabs: 1))
        let first = "100 100 900 600 0 0 1710 1073 ", third = "40 60 800 500 0 0 1710 1073 "
        let three = SavedLayout(workspaces: [a, b], current: 1, frame: first,
                                otherWindows: [SavedWindow(frame: nil, workspaces: [c], current: 0), SavedWindow(frame: third, workspaces: [d], current: 0)],
                                frontWindow: 2)
        let written = LayoutFile.encode(three), back = read(written)
        let want = [SavedWindow(frame: first, workspaces: [a, b], current: 1), SavedWindow(frame: nil, workspaces: [c], current: 0),
                    SavedWindow(frame: third, workspaces: [d], current: 0)]
        if back != three || back?.windows != want { fails.append("three windows read back as \(json(back))") }

        // 3. 0.4.0 reads its own fields of that file: window 1, whole, and the version it accepts.
        // Its top level only; nothing below it changes with several windows.
        struct Older: Decodable { var version: Int; var workspaces: [SavedWorkspace]; var current: Int }
        let old = written.flatMap { try? decoder.decode(Older.self, from: $0) }
        if old?.version != 1 || old?.workspaces != [a, b] || old?.current != 1 {
            fails.append("an older build reads version \(old?.version ?? -1), \(old?.workspaces.map(\.name) ?? []) at \(old?.current ?? -1) of three windows")
        }

        // 4. Every window's terminals count (a restore that opens fewer keeps a copy of the file).
        if three.tabCount != 6 { fails.append("three windows of 3, 2 and 1 tabs count \(three.tabCount)") }

        // 5. The front window: the saved one when it is there, else window 1; a file naming one
        // that is not there still reads.
        for (saved, want) in [(nil, 0), (0, 0), (2, 2), (3, 0), (7, 0), (-1, 0)] as [(Int?, Int)] {
            var layout = three
            layout.frontWindow = saved
            let got = read(LayoutFile.encode(layout))?.frontIndex
            if got != want { fails.append("a saved front window \(saved.map(String.init) ?? "nil") of three puts \(got.map(String.init) ?? "no file") in front") }
        }

        // 6. A saved frame comes back on its own display, exactly while nothing changed there, and
        // inside a display that changed or took over; a damaged one is not used at all.
        let builtIn = CGRect(x: 0, y: 0, width: 1710, height: 1073), external = CGRect(x: 1710, y: -200, width: 2560, height: 1415)
        let smallest = CGSize(width: 520, height: 340)
        let frames: [(String, [CGRect], CGRect?)] = [
            ("40 40 1200 760 0 0 1710 1073 ", [builtIn, external], CGRect(x: 40, y: 40, width: 1200, height: 760)),
            ("2000 100 1200 760 1710 -200 2560 1415 ", [builtIn, external], CGRect(x: 2000, y: 100, width: 1200, height: 760)),
            // The external display's Dock grew: still there, moved up into what is left.
            ("2000 -200 1200 760 1710 -200 2560 1415 ", [builtIn, CGRect(x: 1710, y: -120, width: 2560, height: 1335)], CGRect(x: 2000, y: -120, width: 1200, height: 760)),
            // The external display is gone: the built-in one takes the window, inside it.
            ("2000 100 1200 760 1710 -200 2560 1415 ", [builtIn], CGRect(x: 510, y: 100, width: 1200, height: 760)),
            // Bigger than its display: as big as it.
            ("0 0 3000 2000 0 0 1710 1073 ", [builtIn], builtIn),
            // Far off every display (a huge number): on the first one.
            ("1e300 40 1200 760 0 0 1710 1073 ", [builtIn, external], CGRect(x: 510, y: 40, width: 1200, height: 760)),
            ("nan 40 1200 760 0 0 1710 1073 ", [builtIn], nil),
            ("40 40 inf 760 0 0 1710 1073 ", [builtIn], nil),
            ("40 40 0 0 0 0 1710 1073 ", [builtIn], nil),
            ("40 40 500 760 0 0 1710 1073 ", [builtIn], nil),
            ("40 40 1200", [builtIn], nil),
            ("", [builtIn], nil),
        ]
        for (saved, screens, want) in frames where SavedLayout.placement(saved, minSize: smallest, screens: screens) != want {
            fails.append("a window saved at \"\(saved)\" on \(screens) is put at \(SavedLayout.placement(saved, minSize: smallest, screens: screens).map { "\($0)" } ?? "nil"), want \(want.map { "\($0)" } ?? "nil")")
        }

        // 7. A workspace's colour: written and read back when it has one; one without writes
        // exactly the keys it wrote before; a colour this build can't read (a name a later version
        // added, a number) leaves that workspace without one and the rest of the file as it was.
        var red = workspace("r", tabs: 1)
        red.color = .red
        let coloured = SavedLayout(workspaces: [red, a], current: 1)
        let colouredData = LayoutFile.encode(coloured), colouredText = colouredData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let keys = colouredData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { $0["workspaces"] as? [[String: Any]] }?.map { $0.keys.sorted() } ?? []
        if read(colouredData) != coloured || keys != [["color", "focusedGroup", "name", "root"], ["focusedGroup", "name", "root"]] {
            fails.append("a workspace's colour reads back as \(json(read(colouredData))), with keys \(keys)")
        }
        var plain = coloured
        plain.workspaces[0].color = nil
        for unknown in [#""orange""#, "5"] {
            let back = read(Data(colouredText.replacingOccurrences(of: #""color" : "red""#, with: #""color" : \#(unknown)"#).utf8))
            if !colouredText.contains(#""color" : "red""#) || back != plain { fails.append("a colour saved as \(unknown) reads as \(json(back))") }
        }

        // 8. A workspace's sidebar group. The owner's mock (a group "ExampleCo", blue, of a red
        // workspace and one without a colour of its own, then a green one in no group) is this file
        // byte for byte: the key names are pinned, each member carries the whole group, and a
        // workspace in none writes no key. A group this build can't read leaves only that workspace
        // out of its group, with its colour and its place; the file still reads. A fold this build
        // can't read leaves the group open; a folded one is written as `"collapsed" : true`.
        let mockGroup = SavedSidebarGroup(id: 0, name: "ExampleCo", color: .blue)
        func member(_ name: String, _ color: WorkspaceColor?, _ group: SavedSidebarGroup?) -> SavedWorkspace {
            SavedWorkspace(name: name, root: .group(tabs: [SavedTab()], selected: 0), color: color, sidebarGroup: group)
        }
        let mock = SavedLayout(workspaces: [member("example-v2", .red, mockGroup), member("driver app", nil, mockGroup), member("scratch", .green, nil)])
        let mockFile = #"""
        {
          "current" : 0,
          "version" : 1,
          "workspaces" : [
            {
              "color" : "red",
              "focusedGroup" : 0,
              "name" : "example-v2",
              "root" : {
                "group" : {
                  "selected" : 0,
                  "tabs" : [
                    {

                    }
                  ]
                }
              },
              "sidebarGroup" : {
                "color" : "blue",
                "id" : 0,
                "name" : "ExampleCo"
              }
            },
            {
              "focusedGroup" : 0,
              "name" : "driver app",
              "root" : {
                "group" : {
                  "selected" : 0,
                  "tabs" : [
                    {

                    }
                  ]
                }
              },
              "sidebarGroup" : {
                "color" : "blue",
                "id" : 0,
                "name" : "ExampleCo"
              }
            },
            {
              "color" : "green",
              "focusedGroup" : 0,
              "name" : "scratch",
              "root" : {
                "group" : {
                  "selected" : 0,
                  "tabs" : [
                    {

                    }
                  ]
                }
              }
            }
          ]
        }
        """#
        let mockData = LayoutFile.encode(mock)
        if mockData != Data(mockFile.utf8) || read(mockData) != mock { fails.append("the sidebar's mock is written as \(json(read(mockData)))") }
        /// A layout's file with one workspace's group written as `value` instead.
        func withGroup(_ value: Any, at index: Int, of layout: SavedLayout) -> SavedLayout? {
            guard let data = LayoutFile.encode(layout), var top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var list = top["workspaces"] as? [[String: Any]] else { return nil }
            list[index]["sidebarGroup"] = value
            top["workspaces"] = list
            return read(try? JSONSerialization.data(withJSONObject: top))
        }
        let badGroups: [(String, Any, SavedSidebarGroup?)] = [
            ("a number", 5, nil),
            ("a group without an id", ["color": "blue", "name": "ExampleCo"], nil),
            ("a group whose name is a number", ["color": "blue", "id": 0, "name": 7], nil),
            ("a group with an empty name", ["color": "blue", "id": 0, "name": ""], nil),
            ("a group whose name is only spaces", ["color": "blue", "id": 0, "name": " \n "], nil),
            ("a group whose name has spaces around it", ["color": "blue", "id": 0, "name": " ExampleCo "], mockGroup),
            ("a group colour this build does not know", ["color": "teal", "id": 0, "name": "ExampleCo"], SavedSidebarGroup(id: 0, name: "ExampleCo")),
            ("a key this build does not know in the group", ["color": "blue", "id": 0, "later": [1], "name": "ExampleCo"], mockGroup),
            ("a fold this build cannot read", ["collapsed": "yes", "color": "blue", "id": 0, "name": "ExampleCo"], mockGroup),
            ("a folded group", ["collapsed": true, "color": "blue", "id": 0, "name": "ExampleCo"], SavedSidebarGroup(id: 0, name: "ExampleCo", color: .blue, collapsed: true)),
        ]
        for (name, value, want) in badGroups {
            var expected = mock
            expected.workspaces[0].sidebarGroup = want
            let back = withGroup(value, at: 0, of: mock)
            if back != expected { fails.append("a sidebar group saved as \(name) reads as \(json(back))") }
        }
        var folded = mock
        folded.workspaces[0].sidebarGroup?.collapsed = true
        let foldedText = LayoutFile.encode(folded).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if read(Data(foldedText.utf8)) != folded || foldedText.components(separatedBy: #""collapsed" : true"#).count != 2 || foldedText.contains("false") {
            fails.append("a folded group is written as \(foldedText)")
        }
        // A bad group on the middle one of three: two groups of one with the same name, the middle
        // one in none between them; the same id met again is another group. Neighbours with the
        // same id and another name are still one run (the first one's name is the group's).
        let members = SavedLayout(workspaces: ["a", "b", "c"].map { member($0, nil, mockGroup) })
        let middle = withGroup(5, at: 1, of: members)
        let middleIDs: [Int?] = middle?.workspaces.map { $0.sidebarGroup?.id } ?? []
        var renamed = members
        renamed.workspaces[1].sidebarGroup?.name = "Other"
        let renamedIDs: [Int?] = read(LayoutFile.encode(renamed))?.workspaces.map { $0.sidebarGroup?.id } ?? []
        if middle?.workspaces.map(\.name) != ["a", "b", "c"] || middleIDs != [0, nil, 0] || SidebarOrder.runs(middleIDs) != [0..<1, 1..<2, 2..<3]
            || middle?.workspaces[2].sidebarGroup?.name != "ExampleCo" || renamedIDs != [0, 0, 0] || SidebarOrder.runs(renamedIDs) != [0..<3] {
            fails.append("a bad group on the middle one of three reads as \(json(middle))")
        }

        // 9. An older build (0.5.0's shapes below the top level, which knew no colour or group)
        // reads a file with colours and groups: the same workspaces, in the same order. Case 3's
        // `Older` uses today's `SavedWorkspace`, so it can't tell.
        struct OlderWorkspace: Decodable { var name: String; var directory: String?; var root: SavedNode; var focusedGroup: Int }
        struct OlderFile: Decodable { var version: Int; var workspaces: [OlderWorkspace]; var current: Int }
        let older050 = colouredData.flatMap { try? decoder.decode(OlderFile.self, from: $0) }
        let olderGroups = mockData.flatMap { try? decoder.decode(OlderFile.self, from: $0) }
        if older050?.version != 1 || older050?.workspaces.map(\.name) != ["r", "a"] || older050?.current != 1
            || olderGroups?.workspaces.map(\.name) != ["example-v2", "driver app", "scratch"] || olderGroups?.current != 0 {
            fails.append("an older build reads \(older050?.workspaces.map(\.name) ?? []) at \(older050?.current ?? -1) of a file with colours, \(olderGroups?.workspaces.map(\.name) ?? []) of one with groups")
        }

        // 10. The groups a file holds are the runs of its saved ids: [0, 0, none, 0] is a group of
        // two and a group of one.
        let four = read(LayoutFile.encode(SavedLayout(workspaces: mock.workspaces + [member("later", nil, mockGroup)])))
        let fourIDs: [Int?] = four?.workspaces.map { $0.sidebarGroup?.id } ?? []
        let fourGroups = SidebarOrder.runs(fourIDs).filter { fourIDs[$0.lowerBound] != nil }
        if fourIDs != [0, 0, nil, 0] || fourGroups != [0..<2, 3..<4] { fails.append("saved ids \(fourIDs) are the groups \(fourGroups)") }

        // 11. Each preset opens as itself with one tab in each pane (1, 2, 2, 3 and 4). A live-like
        // tree (a named tab with a folder and an AI session beside a second tab, over a remote tab,
        // stacked at 0.3) copies as its shape alone: no folder, name, host, session or tab in its JSON.
        let presetTabs = PaneLayout.presets.map { $0.layout.root.tabCount }
        let notThemselves = PaneLayout.presets.filter { PaneLayout($0.layout.root) != $0.layout }.map(\.name)
        let session = SavedAISession(tool: .claude, id: "11111111-2222-3333-4444-555555555555", directory: "/tmp/ai", config: nil)
        let live = SavedNode.split(vertical: false, ratio: 0.3,
                                   first: .group(tabs: [SavedTab(title: "kept-name", directory: "/tmp", ai: session), SavedTab()], selected: 1),
                                   second: .group(tabs: [SavedTab(ssh: "tester@host.invalid")], selected: 0))
        let copied = PaneLayout(live)
        let copiedText = (try? encoder.encode(copied)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let leaked = ["directory", "title", "ssh", "ai", "tabs"].filter { copiedText.contains("\"\($0)\"") }
        if presetTabs != [1, 2, 2, 3, 4] || !notThemselves.isEmpty || copied != .split(vertical: false, ratio: 0.3, first: .pane, second: .pane) || !leaked.isEmpty {
            fails.append("presets open with \(presetTabs) tabs (not as themselves: \(notThemselves)); a live tree copies as \(copiedText) (keeps \(leaked))")
        }

        // 12. A window's default layout: on windows 1 and 3 of three, read back per window. Without
        // one no key is written at either level, so a 0.5.1 file is written back byte for byte. A
        // value this build can't read, put on windows 1 and 3 at once, leaves those two without a
        // default and the rest as it was; a ratio out of range is kept as read (clamped where it
        // opens). The older fields are as strict as they were. 0.5.0's shapes, which know no
        // default, still read the file.
        let grid = PaneLayout.presets[4].layout
        let odd = PaneLayout.split(vertical: false, ratio: 0.3, first: .pane, second: .split(vertical: true, ratio: 0.7, first: .pane, second: .pane))
        var defaults = three
        defaults.newWorkspaceLayout = grid
        defaults.otherWindows?[1].newWorkspaceLayout = odd
        let defaultsData = LayoutFile.encode(defaults), defaultsBack = read(defaultsData)
        let threeText = written.flatMap { String(data: $0, encoding: .utf8) } ?? "newWorkspaceLayout"
        if defaultsBack != defaults || defaultsBack?.windows.map(\.newWorkspaceLayout) != [grid, nil, odd]
            || threeText.contains("newWorkspaceLayout") || back.flatMap(LayoutFile.encode) != written {
            fails.append("defaults on windows 1 and 3 read back as \(json(defaultsBack)); none written as \(threeText)")
        }
        /// The defaults file with window 1's and window 3's default written as `value` instead.
        func withDefault(_ value: Any) -> SavedLayout? {
            guard let data = defaultsData, var top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var others = top["otherWindows"] as? [[String: Any]] else { return nil }
            top["newWorkspaceLayout"] = value
            others[1]["newWorkspaceLayout"] = value
            top["otherWindows"] = others
            return read(try? JSONSerialization.data(withJSONObject: top))
        }
        let outOfRange = PaneLayout.split(vertical: true, ratio: 7, first: .pane, second: .pane)
        let badDefaults: [(String, Any, PaneLayout?)] = [
            ("null", NSNull(), nil),
            ("a shape a later build added", ["triple": [String: Any]()], nil),
            ("a number", 5, nil),
            ("a split without its sides", ["split": ["vertical": true]], nil),
            ("a pane that is a number", ["pane": 5], nil),
            ("a ratio of 7", ["split": ["first": ["pane": [String: Any]()], "ratio": 7, "second": ["pane": [String: Any]()], "vertical": true]], outOfRange),
        ]
        for (name, value, want) in badDefaults {
            var expected = defaults
            expected.newWorkspaceLayout = want
            expected.otherWindows?[1].newWorkspaceLayout = want
            let got = withDefault(value)
            if got != expected { fails.append("a default saved as \(name) reads as \(json(got))") }
        }
        // The fields that were there before are still read as the synthesized decoders read them
        // (the same nine files fail at 0.5.1): without one that is required, or with one of the
        // wrong kind, at the top level or in window 3's record, the file does not read at all, so
        // `LayoutFile.load` keeps it aside instead of opening half of it. nil = the key removed.
        let stillRequired: [(String, Bool, String, Any?)] = [
            ("no version", false, "version", nil), ("no current", false, "current", nil), ("no workspaces", false, "workspaces", nil),
            ("a frame that is a number", false, "frame", 5), ("other windows that are a number", false, "otherWindows", 5),
            ("a front window that is a word", false, "frontWindow", "x"),
            ("window 3 without current", true, "current", nil), ("window 3 without workspaces", true, "workspaces", nil),
            ("window 3's frame as a number", true, "frame", 5),
        ]
        for (name, inWindow, key, value) in stillRequired {
            guard let data = defaultsData, var top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var others = top["otherWindows"] as? [[String: Any]] else { fails.append("the defaults file is not written"); break }
            if inWindow { others[1][key] = value; top["otherWindows"] = others } else { top[key] = value }
            if let got = read(try? JSONSerialization.data(withJSONObject: top)) { fails.append("a file with \(name) reads, as \(json(got))") }
        }
        struct OlderWindow: Decodable { var frame: String?; var workspaces: [OlderWorkspace]; var current: Int }
        struct OlderWindows: Decodable { var version: Int; var workspaces: [OlderWorkspace]; var current: Int; var frame: String?; var otherWindows: [OlderWindow]?; var frontWindow: Int? }
        let olderWindows = defaultsData.flatMap { try? decoder.decode(OlderWindows.self, from: $0) }
        if olderWindows?.version != 1 || olderWindows?.workspaces.map(\.name) != ["a", "b"] || olderWindows?.current != 1
            || olderWindows?.otherWindows?.map { $0.workspaces.map(\.name) } != [["c"], ["d"]] || olderWindows?.frontWindow != 2 {
            fails.append("0.5.0 reads \(olderWindows?.workspaces.map(\.name) ?? []) and \(olderWindows?.otherWindows?.map { $0.workspaces.map(\.name) } ?? []) of a file with defaults")
        }
        return fails
    }
}

extension PaneLayout {
    /// 13. Where a layout's panes lie (`rects`), what the chooser offers (`choices`), and the
    /// chooser's rule for the pick, the box and the default after Open (`LayoutChoice`).
    static func selfCheck() -> [String] {
        var fails: [String] = []
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
        let layouts = presets.map(\.layout), names = presets.map(\.name), box = r(0, 0, 100, 60)
        let two = { (vertical: Bool, ratio: Double) in PaneLayout.split(vertical: vertical, ratio: ratio, first: .pane, second: .pane) }
        let uneven = two(false, 0.3)

        // The panes in reading order, y going down. Stacked at 0.3 tells the two sides apart (every
        // preset is even); a ratio out of range is drawn clamped; with a gap the sides share what
        // is left beside it, as two panes share what is left beside their divider.
        let drawn: [(String, [CGRect], [CGRect])] = [
            ("One pane", layouts[0].rects(in: box), [box]),
            ("Side by side", layouts[1].rects(in: box), [r(0, 0, 50, 60), r(50, 0, 50, 60)]),
            ("Stacked", layouts[2].rects(in: box), [r(0, 0, 100, 30), r(0, 30, 100, 30)]),
            ("Main and two", layouts[3].rects(in: box), [r(0, 0, 50, 60), r(50, 0, 50, 30), r(50, 30, 50, 30)]),
            ("Grid of four", layouts[4].rects(in: box), [r(0, 0, 50, 30), r(0, 30, 50, 30), r(50, 0, 50, 30), r(50, 30, 50, 30)]),
            ("Stacked at 0.3", uneven.rects(in: box), [r(0, 0, 100, 18), r(0, 18, 100, 42)]),
            ("a ratio of 7", two(true, 7).rects(in: box), [r(0, 0, 95, 60), r(95, 0, 5, 60)]),
            ("a ratio of -1", two(true, -1).rects(in: box), [r(0, 0, 5, 60), r(5, 0, 95, 60)]),
            ("Main and two with an 8 pt gap", layouts[3].rects(in: r(0, 0, 1000, 600), gap: 8), [r(0, 0, 496, 600), r(504, 0, 496, 296), r(504, 304, 496, 296)]),
            ("Grid of four in a tile", layouts[4].rects(in: r(4, 4, 56, 34), gap: 2), [r(4, 4, 27, 16), r(4, 22, 27, 16), r(33, 4, 27, 16), r(33, 22, 27, 16)]),
        ]
        for (name, got, want) in drawn where got != want { fails.append("\(name) is drawn as \(got)") }

        // What is offered: the presets alone for a one-pane workspace in a window without a
        // default; a default that is no preset after them; then the workspace on screen's shape,
        // when it is none of those. A default or a workspace that is a preset adds nothing, and a
        // workspace in the copied default adds nothing more.
        let offered: [(String, [(name: String, layout: PaneLayout)], [String], PaneLayout?)] = [
            ("no default, one pane", choices(default: nil, current: .pane, currentName: "x"), names, nil),
            ("a copied default", choices(default: uneven, current: .pane, currentName: "x"), names + ["Copied layout"], uneven),
            ("a two-pane workspace at 0.3", choices(default: nil, current: uneven, currentName: "x"), names + ["Like “x”"], uneven),
            ("a copied default and another shape on screen", choices(default: uneven, current: two(true, 0.7), currentName: "api"), names + ["Copied layout", "Like “api”"], two(true, 0.7)),
            ("a preset as default, a preset on screen", choices(default: layouts[1], current: layouts[4], currentName: "x"), names, nil),
            ("the copied default on screen", choices(default: uneven, current: uneven, currentName: "x"), names + ["Copied layout"], uneven),
        ]
        for (name, got, want, last) in offered where got.map(\.name) != want || Array(got.map(\.layout).prefix(layouts.count)) != layouts || (last != nil && got.last?.layout != last) {
            fails.append("with \(name) the chooser offers \(got.map(\.name))")
        }

        // The chooser's rule. `state` = the pick, the box, and the default Open would leave.
        func state(_ c: LayoutChoice) -> String { "\(c.selected) \(c.ticked ? "ticked" : "unticked") → \(c.newDefault.map { d in names[layouts.firstIndex(of: d) ?? 0] } ?? "none")" }
        var steps: [(String, String, String)] = []
        var none = LayoutChoice(entries: presets, default: nil)
        steps.append(("no default: opens on One pane, unticked", state(none), "0 unticked → none"))
        none.move(-1)
        steps.append(("← at the first tile stays", state(none), "0 unticked → none"))
        none.ticked = true
        none.move(-1)
        steps.append(("a move that goes nowhere keeps the tick", state(none), "0 ticked → One pane"))
        none.move(1)
        none.ticked = true
        steps.append(("ticked on Side by side: Open makes it the default", state(none) + ", opens \(names[layouts.firstIndex(of: none.opened) ?? 0])", "1 ticked → Side by side, opens Side by side"))
        none.move(1)
        steps.append(("ticked, then moved on: the box is clear and no default is set", state(none), "2 unticked → none"))
        none.move(99)
        none.move(1)
        steps.append(("→ stops at the last tile", state(none), "4 unticked → none"))
        var some = LayoutChoice(entries: presets, default: layouts[2])
        steps.append(("a default: opens on it, ticked", state(some) + ", default at \(some.defaultIndex.map(String.init) ?? "none")", "2 ticked → Stacked, default at 2"))
        some.pick(3)
        steps.append(("another tile, unticked: a one-off, the default stays", state(some), "3 unticked → Stacked"))
        some.ticked = true
        steps.append(("another tile, ticked: it replaces the default", state(some), "3 ticked → Main and two"))
        some.pick(2)
        steps.append(("back on the default's tile it is ticked again", state(some), "2 ticked → Stacked"))
        some.ticked = false
        steps.append(("the default's tile unticked: Open clears the default", state(some), "2 unticked → none"))
        for (name, got, want) in steps where got != want { fails.append("the chooser, \(name): \(got), want \(want)") }
        return fails
    }
}

extension LayoutFile {
    /// Restart-safe saving (`writeWhole`, `save`), the launch marker, the notices and the
    /// quit-reason rule. Everything it writes stays under `dir`. Returns the failures.
    static func selfCheck(in dir: URL) -> [String] {
        var fails: [String] = []
        let fm = FileManager.default, root = dir.appendingPathComponent("restart-safe")
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        func temps(_ folder: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".tmp") } }

        let file = root.appendingPathComponent("layouts.json")
        try? writeWhole(Data("old".utf8), to: file)
        do { try writeWhole(Data("new".utf8), to: file) } catch { fails.append("writeWhole threw \(error)") }
        if text(file) != "new" || !temps(root).isEmpty { fails.append("writeWhole does not replace the file cleanly: \(text(file) ?? "nil"), temps \(temps(root))") }
        chmod(file.path, 0o600)
        try? writeWhole(Data("private".utf8), to: file)
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]) as? Int
        if mode != 0o600 || text(file) != "private" { fails.append("writeWhole over a 0600 file leaves mode \(String(mode ?? 0, radix: 8))") }
        // A write killed half way leaves its temp file behind, here longer than the next write.
        try? Data("a killed write left this much".utf8).write(to: root.appendingPathComponent(".layouts.json.tmp"))
        try? writeWhole(Data("next".utf8), to: file)
        if text(file) != "next" || !temps(root).isEmpty { fails.append("a killed write's temp file is not reused whole: \(text(file) ?? "nil"), temps \(temps(root))") }
        // A failure after the temp file is written (here the rename: a folder holds the name).
        let blocked = root.appendingPathComponent("blocked.json")
        try? fm.createDirectory(at: blocked.appendingPathComponent("inside"), withIntermediateDirectories: true)
        var renameThrew = false
        do { try writeWhole(Data("new".utf8), to: blocked) } catch { renameThrew = true }
        if !renameThrew || !temps(root).isEmpty { fails.append("a failed rename: threw=\(renameThrew) temps \(temps(root))") }

        let readOnly = root.appendingPathComponent("read-only"), kept = readOnly.appendingPathComponent("layouts.json")
        try? fm.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try? writeWhole(Data("old".utf8), to: kept)
        chmod(readOnly.path, 0o555)
        var threw = false
        do { try writeWhole(Data("new".utf8), to: kept) } catch { threw = true }
        if !threw || text(kept) != "old" || !temps(readOnly).isEmpty { fails.append("a failed write: threw=\(threw) file=\(text(kept) ?? "nil") temps \(temps(readOnly))") }
        let saveError = save(SavedLayout(workspaces: []), to: kept)
        if saveError == nil || text(kept) != "old" { fails.append("LayoutFile.save into a read-only folder: error=\(saveError.map { "\($0)" } ?? "nil") file=\(text(kept) ?? "nil")") }
        let readOnlyMarker = LaunchMarker.began(in: readOnly)
        var cocoaError: Error? // what `save` gets when it cannot make the folder
        do { try fm.createDirectory(at: readOnly.appendingPathComponent("sub"), withIntermediateDirectories: true) } catch { cocoaError = error }
        chmod(readOnly.path, 0o755)
        if readOnlyMarker != .clean { fails.append("a marker that could not be written counted as an unclean exit") }

        // Only a volume without the full flush falls back to fsync; a drive's own failure fails the write.
        for (code, fallsBack) in [(ENOTSUP, true), (EOPNOTSUPP, true), (ENOTTY, true), (EINVAL, true), (EIO, false), (ENOSPC, false)]
        where fullFlushUnsupported(code) != fallsBack {
            fails.append("a full flush failing with \(String(cString: strerror(code))) \(fallsBack ? "does not fall" : "falls") back to fsync")
        }
        for (code, fallsBack) in [(ENOTSUP, true), (EIO, false)] {
            let flushed = root.appendingPathComponent("flush.json")
            try? writeWhole(Data("old".utf8), to: flushed)
            var threw = false
            do { try writeWhole(Data("new".utf8), to: flushed, flush: { _ in errno = code; return -1 }) } catch { threw = true }
            if threw == fallsBack || text(flushed) != (fallsBack ? "new" : "old") || !temps(root).isEmpty {
                fails.append("a write whose full flush fails with \(String(cString: strerror(code))): threw=\(threw) file=\(text(flushed) ?? "nil") temps \(temps(root))")
            }
        }

        // What a launch found: no file, a file it can't read (kept aside), or one with its date.
        let found = root.appendingPathComponent("found"), saved = found.appendingPathComponent("layouts.json")
        try? fm.createDirectory(at: found, withIntermediateDirectories: true)
        let missing = loadWithNotice(saved)
        try? Data("{ torn".utf8).write(to: saved)
        let torn = loadWithNotice(saved)
        save(SavedLayout(workspaces: []), to: saved)
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        try? fm.setAttributes([.modificationDate: at], ofItemAtPath: saved.path)
        let good = loadWithNotice(saved)
        if missing.layout != nil || missing.found != .none || torn.layout != nil || torn.found != .unreadable
            || !fm.fileExists(atPath: saved.path + ".unreadable") || good.layout == nil || good.found != .restored(savedAt: at) {
            fails.append("what a launch found: missing=\(missing.found) torn=\(torn.found) saved=\(good.found) (want restored at \(at))")
        }

        let markers = root.appendingPathComponent("marker"), marker = LaunchMarker.url(in: markers)
        let first = LaunchMarker.began(in: markers), held = text(marker) ?? ""
        let second = LaunchMarker.began(in: markers)
        LaunchMarker.ended(in: markers)
        let gone = !fm.fileExists(atPath: marker.path) && !fm.fileExists(atPath: LaunchMarker.unsavedURL(in: markers).path)
        let third = LaunchMarker.began(in: markers)
        LaunchMarker.ended(in: markers, saved: false)
        let onlyUnsaved = !fm.fileExists(atPath: marker.path) && fm.fileExists(atPath: LaunchMarker.unsavedURL(in: markers).path) // removed, nothing written
        let fourth = LaunchMarker.began(in: markers), fifth = LaunchMarker.began(in: markers)
        LaunchMarker.ended(in: markers)
        if first != .clean || !held.hasPrefix("\(getpid()) ") || second != .unclean || !gone || third != .clean || !onlyUnsaved || fourth != .unsaved || fifth != .unclean {
            fails.append("launch marker: first=\(first) holds=\(held.prefix(40)) second=\(second) removed=\(gone) afterClean=\(third) onlyUnsavedLeft=\(onlyUnsaved) afterUnsaved=\(fourth) then=\(fifth)")
        }
        // A launch that ends with its own message (`fatal`) leaves what it found for the next one.
        for want in [LaunchMarker.LastRun.clean, .unsaved, .unclean] {
            LaunchMarker.ended(in: markers)
            unlink(LaunchMarker.unsavedURL(in: markers).path)
            if want != .clean { _ = LaunchMarker.began(in: markers) }
            if want == .unsaved { LaunchMarker.ended(in: markers, saved: false) }
            let got = LaunchMarker.began(in: markers)
            LaunchMarker.putBack(got, in: markers)
            let again = LaunchMarker.began(in: markers)
            if got != want || again != want { fails.append("a launch that exits with its own message after \(want) leaves \(again) (found \(got))") }
        }
        // The same after an unsaved quit, when the launch cannot write its own marker (a folder
        // holds the temp file's name, as a full disk would fail it).
        LaunchMarker.ended(in: markers, saved: false)
        let blocker = markers.appendingPathComponent(".running.tmp")
        try? fm.createDirectory(at: blocker, withIntermediateDirectories: true)
        let blockedRun = LaunchMarker.began(in: markers)
        LaunchMarker.putBack(blockedRun, in: markers)
        try? fm.removeItem(at: blocker)
        let afterBlocked = LaunchMarker.began(in: markers)
        if blockedRun != .unsaved || afterBlocked != .unsaved { fails.append("an unsaved quit, then a launch whose marker cannot be written and that exits with its own message, leaves \(afterBlocked) (found \(blockedRun))") }
        LaunchMarker.ended(in: markers)

        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 12, hour: 21, minute: 50)) ?? Date()
        let today = now.addingTimeInterval(-7 * 60)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now) ?? now) ?? now
        let short = today.formatted(date: .omitted, time: .shortened), long = yesterday.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        // Across New Year the day and time, no year; a save over ~10 months old with its year.
        let newYear = calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 0, minute: 5)) ?? now
        let lastMinute = newYear.addingTimeInterval(-7 * 60), lastYear = calendar.date(byAdding: .year, value: -1, to: yesterday) ?? now
        if LaunchNotice.time(lastMinute, now: newYear) != lastMinute.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            || LaunchNotice.time(lastYear, now: now) != lastYear.formatted(date: .numeric, time: .omitted) {
            fails.append("a save across New Year or from long ago: \(LaunchNotice.time(lastMinute, now: newYear)) | \(LaunchNotice.time(lastYear, now: now))")
        }
        let unclean = "Termspace quit unexpectedly", unreadable = "The file is kept as layouts.json.unreadable. Termspace started with one new workspace."
        let back = { (at: String) in "Your workspaces are back as saved \(at). Running programs were not restarted." }
        let rows: [(LaunchMarker.LastRun, LaunchNotice.Layout, (String, String)?)] = [
            (.clean, .restored(savedAt: today), nil),
            (.clean, .none, nil),
            (.clean, .unreadable, ("Couldn't read workspaces", unreadable)),
            (.unclean, .restored(savedAt: today), (unclean, back("at " + short))),
            (.unclean, .restored(savedAt: yesterday), (unclean, back("on " + long))),
            (.unclean, .none, (unclean, "Nothing had been saved yet, so this is a fresh start.")),
            (.unclean, .unreadable, (unclean, unreadable)),
            (.unsaved, .restored(savedAt: today), ("Couldn't save at quit", back("at " + short))),
            (.unsaved, .none, ("Couldn't save at quit", "Nothing had been saved yet, so this is a fresh start.")),
        ]
        for (last, layout, want) in rows {
            let got = LaunchNotice.text(lastRun: last, layout: layout, restored: 2, of: 2, now: now)
            if got?.title != want?.0 || got?.body != want?.1 { fails.append("notice for \(last) \(layout): \(got.map { "\($0.title) / \($0.body)" } ?? "none")") }
        }
        if short == long { fails.append("an earlier day's time is shown without its date: \(long)") }
        // What came back of the file: some tabs, or none (the store then opens one new workspace).
        for (restored, saved, want) in [(1, 3, "1 of 3 tabs are back as saved at \(short). Running programs were not restarted."),
                                        (0, 3, "The tabs saved at \(short) could not open, so these are new tabs.")] {
            let got = LaunchNotice.text(lastRun: .unclean, layout: .restored(savedAt: today), restored: restored, of: saved, now: now)
            if got?.body != want { fails.append("notice for \(restored) of \(saved) tabs back: \(got?.body ?? "none")") }
        }
        let full = LaunchNotice.saveFailed(POSIXError(.ENOSPC), savedAt: today, now: now)
        let denied = LaunchNotice.saveFailed(POSIXError(.EACCES), savedAt: nil, now: now)
        if full.title != "Couldn't save workspaces"
            || full.body != "No space left on device. Kept the save from \(short); retrying at the next change."
            || denied.body != "Permission denied. Trying again at the next change." {
            fails.append("save failure notice: \(full.title) / \(full.body) | \(denied.body)")
        }
        // A Cocoa error: its POSIX reason, or a short one of the notice's own; one full stop.
        let folderDenied = cocoaError.map { LaunchNotice.saveFailed($0, savedAt: nil, now: now).body }
        let other = LaunchNotice.saveFailed(CocoaError(.coderInvalidValue), savedAt: nil, now: now).body
        if folderDenied != "Permission denied. Trying again at the next change." || other != "The file could not be written. Trying again at the next change." {
            fails.append("save failure notice for a Cocoa error: \(folderDenied ?? "no error") | \(other)")
        }

        for code in [kAERestart, kAEShutDown, kAEReallyLogOut, kAELogOut, kAEShowRestartDialog, kAEShowShutdownDialog] {
            for attribute in [false, true] where !QuitEvent.isSessionEnd(QuitEvent.make(reason: code, asAttribute: attribute)) {
                fails.append("a quit for \(QuitEvent.reason(QuitEvent.make(reason: code)) ?? "?") (attribute: \(attribute)) is not a session end")
            }
        }
        let notEnds: [(String, NSAppleEventDescriptor?)] = [("no reason", QuitEvent.make(reason: nil)), ("quit all", QuitEvent.make(reason: kAEQuitAll)),
                                                            ("no event (⌘Q)", nil), ("an open event", QuitEvent.make(reason: kAERestart, eventID: kAEOpenApplication))]
        for (name, event) in notEnds where QuitEvent.isSessionEnd(event) { fails.append("\(name) counted as a session end") }
        if QuitEvent.reason(QuitEvent.make(reason: kAERestart)) != "rest" { fails.append("the reason reads as \(QuitEvent.reason(QuitEvent.make(reason: kAERestart)) ?? "nil")") }
        return fails
    }
}
