import AppKit
import UniformTypeIdentifiers
import TerminalAdapter

/// The colours of the app's own surfaces. They follow the app theme, the appearance setting and
/// (with "Match terminal theme") the terminal theme: the app sets `current` (see
/// `AppDelegate.applyChrome`) and everything reads from it.
@MainActor
enum Palette {
    static var current = ChromeColors(AppTheme.frost.colors(dark: true))
    static var window: NSColor { current.window }
    static var pane: NSColor { current.pane }
    static var strip: NSColor { current.strip }
    static var header: NSColor { current.header }
    static var headerFocused: NSColor { current.headerFocused }
    static var chip: NSColor { current.chip }
    static var hairline: NSColor { current.hairline }
    static var text: NSColor { current.text }
    static var secondary: NSColor { current.secondary }
    static var muted: NSColor { current.muted }
    static var accent: NSColor { current.accent }
    static var working: NSColor { current.working }
    static var onAccent: NSColor { current.onAccent }
    static var activeTab: NSColor { current.activeTab }
    static var success: NSColor { current.success }
    static var warning: NSColor { current.warning }
    static var danger: NSColor { current.danger }
    static var sidebar: NSColor { current.sidebar }
    static var elevated: NSColor { current.elevated }
    static var activeSurface: NSColor { current.activeSurface }
    /// Dark surfaces with light text on them, or the other way round.
    static var isDark: Bool { ThemeColor(current.window)?.isDark ?? true }
}

/// A view that copied `Palette` colours into its layer or its subviews. Views that only use
/// `Palette` while drawing need nothing: they are redrawn.
@MainActor
protocol ChromeColored {
    /// Copies the colours again.
    func applyChrome()
}

extension NSView {
    /// `Palette.current` changed: every view below this one takes the new colours and is redrawn.
    func chromeChanged() {
        // Not the terminals: they show the engine's own picture and take their colours from its
        // config. Asking AppKit to redraw one could put an empty picture in its place.
        if self is TerminalSurfaceView { return }
        (self as? ChromeColored)?.applyChrome()
        needsDisplay = true
        subviews.forEach { $0.chromeChanged() }
    }
}

/// Pasteboard type for a tab being dragged within this app. Carries the tab's UUID only.
let tabDragType = NSPasteboard.PasteboardType("com.amaraa87.termspace.tab")

/// A pane group: its header (the tab strip) on top, the selected tab's terminal below.
/// All tab surfaces stay as subviews (hidden unless selected), so switching tabs never reflows.
@MainActor
final class PaneGroupView: NSView, ChromeColored {
    let group: PaneGroup
    unowned let controller: WorkspaceController
    private let strip: TabStripView
    private let content = PaneDropView()
    var isFocusedGroup = false {
        didSet { if oldValue != isFocusedGroup { showBorder(); strip.refresh() } } // the header's tone follows focus too
    }

    init(group: PaneGroup, controller: WorkspaceController) {
        self.group = group
        self.controller = controller
        strip = TabStripView(group: group, controller: controller)
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        applyChrome()
        addSubview(content)
        addSubview(strip)
        // `self.controller` (unowned), not the init parameter: capturing that one strongly made a
        // cycle controller → this view → closure → controller, and a closed workspace never went away.
        let tab = { [weak self] (id: UUID) in self?.controller.groups.flatMap(\.tabs).first { $0.id == id } }
        content.canDrop = { [weak self] id, zone in
            guard let self, let tab = tab(id) else { return false }
            return self.controller.canDrop(tab, on: self.group, zone)
        }
        content.onDrop = { [weak self] id, zone in
            guard let self, let tab = tab(id) else { return false }
            return self.controller.drop(tab, on: self.group, zone)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pane group")
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyChrome() {
        layer?.backgroundColor = Palette.pane.cgColor
        accentBorder = nil
        showBorder()
    }

    /// Which border is showing. `refresh` runs on every title change of a tab here, so the
    /// layer is only touched when this changes.
    private var accentBorder: Bool?

    /// The pane with the keyboard wears the accent, a little thicker; with one pane there is
    /// nothing to tell apart. The others get the theme's plain border line.
    private func showBorder() {
        let focused = isFocusedGroup && controller.groups.count > 1
        guard focused != accentBorder else { return }
        accentBorder = focused
        layer?.borderColor = (focused ? Palette.accent : Palette.hairline).cgColor
        layer?.borderWidth = focused ? 1.5 : 1
    }

    override func layout() {
        super.layout()
        let stripH = TabStripView.height
        strip.frame = NSRect(x: 0, y: bounds.height - stripH, width: bounds.width, height: stripH)
        // 2 pt in from the sides and the bottom, whichever border is showing: a terminal must
        // not change size (and send its program a resize) when the focus moves.
        content.frame = NSRect(x: 2, y: 2, width: bounds.width - 4, height: bounds.height - stripH - 2)
        for tab in group.tabs { tab.surface.frame = content.bounds }
    }

    /// Starts renaming `tab` in place, as a double-click on it does.
    func beginRename(_ tab: Tab) {
        strip.subviews.compactMap { $0 as? TabItemView }.first { $0.tab === tab }?.beginRename()
    }

    /// Syncs subviews with the model: hosts every tab's surface, shows the selected one.
    func refresh() {
        showBorder()
        let selected = group.selected
        for tab in group.tabs {
            if tab.surface.superview !== content {
                tab.surface.frame = content.bounds
                tab.surface.autoresizingMask = [.width, .height]
                content.addSubview(tab.surface)
            }
            let show = tab === selected
            tab.surface.isHidden = !show
            tab.surface.setVisible(show && controller.shows(group))
        }
        strip.refresh()
        needsLayout = true
    }
}

/// The header of one pane group: its tabs, then a chip that says where the tab in front is, and
/// at the right the group's state and its buttons. Tabs reorder and move between groups by drag
/// and drop. It draws from `Palette` each time, so it holds no colour of its own.
@MainActor
final class TabStripView: NSView, ShortcutHinting {
    static let height: CGFloat = 32 // UI-Layout-Spec.json center.paneHeaderHeight
    /// A tab is as wide as its title needs, within these.
    static let tabWidths: ClosedRange<CGFloat> = 72...200
    /// A longer chip text is cut in the middle.
    static let maxChipText: CGFloat = 180
    private static let chipFont = NSFont.systemFont(ofSize: 11)

    let group: PaneGroup
    unowned let controller: WorkspaceController
    private var items: [TabItemView] = []
    /// Added first: the self-test finds "+" as the strip's first button.
    private let addButton = TitleBarButton(symbol: "plus")
    let zoomButton = TitleBarButton(symbol: TabStripView.zoomSymbol)
    let moreButton = TitleBarButton(symbol: "ellipsis")
    private static let zoomSymbol = "arrow.up.left.and.arrow.down.right", unzoomSymbol = "arrow.down.right.and.arrow.up.left"
    private var dropIndex: Int? { didSet { needsDisplay = true } }

    /// What the chip was last made from. Compared on every refresh, so the text is only put
    /// together and measured when one of these changed.
    private struct ChipSource: Equatable { var workspace, directory: String; var branch: String?; var remote: String? }
    private var chipSource: ChipSource?
    /// "workspace • branch", or "workspace • folder" outside a repository.
    private(set) var chipText = ""
    private var chipTextWidth: CGFloat = 0
    /// Empty = the pane is too narrow for the chip.
    private var chipFrame = NSRect.zero
    private var dotFrame = NSRect.zero
    private var spoken = ""

    init(group: PaneGroup, controller: WorkspaceController) {
        self.group = group
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes([tabDragType])
        for (button, label, action) in [(addButton, "New tab", #selector(newTab)), (zoomButton, "Zoom pane", #selector(toggleZoom)),
                                        (moreButton, "Pane actions", #selector(showMenu))] {
            button.symbolSize = 13
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
            addSubview(button)
        }
        moreButton.toolTip = "Pane actions"
        applyShortcuts()
        // A named group for assistive tools; the tabs and buttons stay their own elements inside it.
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The tooltips that name a shortcut, from the table (they change with the user's keys).
    func applyShortcuts() {
        addButton.toolTip = Shortcuts.hint("New tab", "tab.new")
        zoomButton.toolTip = Shortcuts.hint(zoomButton.symbol == Self.unzoomSymbol ? "Unzoom pane" : "Zoom pane", "pane.zoom")
    }

    // MARK: Commands (the buttons and the "…" menu)

    @objc private func newTab() { controller.addTab(to: group) }

    /// Split and zoom act on the pane with the keyboard, so this pane takes it first.
    private func focusHere() { if let tab = group.selected { controller.focus(tab) } }
    @objc private func toggleZoom() { focusHere(); controller.toggleZoom() }
    @objc private func splitRight() { focusHere(); controller.split(vertical: true) }
    @objc private func splitDown() { focusHere(); controller.split(vertical: false) }
    @objc private func renameTab() { items.first { $0.isSelected }?.beginRename() }
    @objc private func closeTab() { if let tab = group.selected { controller.close(tab) } }

    /// This pane's commands. Built for each click, so there is no second state to keep in step.
    /// The items carry no key equivalents: the main menu owns the real shortcuts.
    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false // "Zoom Pane" is switched off by hand below
        for (title, action) in [("New Tab", #selector(newTab)), ("Split Right", #selector(splitRight)), ("Split Down", #selector(splitDown)),
                                ("Rename Tab", #selector(renameTab)), ("Zoom Pane", #selector(toggleZoom)), ("Close Tab", #selector(closeTab))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            if action == #selector(toggleZoom) {
                item.isEnabled = controller.groups.count > 1 // with one pane there is nothing to zoom
                item.state = controller.zoomedGroup === group ? .on : .off
            }
        }
        return menu
    }

    // ponytail: like the workspace switcher's, the menu opens when the mouse button comes up,
    // so press-drag-release does not pick an item. That needs a mouseDown override.
    @objc private func showMenu() {
        // NSButton counts y downwards: this point is 4 pt under the button's left corner.
        makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
        moreButton.syncHover()
    }

    // MARK: State

    /// The strongest state among the group's tabs: one that wants attention, then one at work.
    /// Only signals the terminal engine parsed; nothing else is ever shown as a state.
    private var state: (color: NSColor, label: String)? {
        let mark = group.tabs.reduce(Attention.none) { max($0, $1.attention) }
        if let color = mark.color, let label = mark.label { return (color, label) }
        return group.tabs.contains(where: \.isWorking) ? (Palette.working, "working") : nil
    }

    /// Runs on every title change of a tab in this group (a program can send thousands a
    /// second): it compares and marks for redraw, and reads nothing from disk.
    func refresh() {
        let tabs = group.tabs
        if items.map(\.tab.id) != tabs.map(\.id) {
            items.forEach { $0.removeFromSuperview() }
            items = tabs.map { TabItemView(tab: $0, controller: controller) }
            items.forEach { addSubview($0) }
        }
        for item in items {
            item.isSelected = item.tab === group.selected
            item.isAlone = tabs.count == 1
            item.refresh()
        }
        let symbol = controller.zoomedGroup === group ? Self.unzoomSymbol : Self.zoomSymbol
        if zoomButton.symbol != symbol {
            zoomButton.symbol = symbol
            zoomButton.setAccessibilityLabel(symbol == Self.unzoomSymbol ? "Unzoom pane" : "Zoom pane")
            zoomButton.toolTip = Shortcuts.hint(symbol == Self.unzoomSymbol ? "Unzoom pane" : "Zoom pane", "pane.zoom")
        }
        showChip()
        // The chip and the dot are drawn, not controls, so the strip says them.
        let words = chipText + (state.map { ", \($0.label)" } ?? "")
        if words != spoken {
            spoken = words
            setAccessibilityLabel("Tabs, " + words)
        }
        needsLayout = true
        needsDisplay = true
    }

    /// The chip says where the tab in front is: its workspace, and the branch of its own folder
    /// (two panes of one workspace can be in different worktrees). Outside a repository, or
    /// before the branch has been read, it is the folder. This only looks the branch up. A read
    /// (in the background, see `GitBranches`) is asked for when the chip starts to speak for
    /// another folder: a tab was selected, closed or moved here, or its shell changed folder.
    private func showChip() {
        let tab = group.selected
        // A remote tab is on another machine: the chip names the host, and no branch of a folder
        // here (the one its shell was in before it connected) is shown for it.
        let remote = tab?.showsAsRemote == true ? tab?.ssh : nil
        let directory = tab?.directory ?? controller.workingDirectory ?? "~"
        let source = ChipSource(workspace: controller.name, directory: directory, branch: remote == nil ? GitBranches.shared.known(directory) : nil, remote: remote)
        guard source != chipSource else { return }
        if remote == nil, directory != chipSource?.directory || chipSource?.remote != nil { GitBranches.shared.reload(directory) }
        chipSource = source
        chipText = source.workspace + " • " + (remote ?? source.branch ?? (directory as NSString).abbreviatingWithTildeInPath)
        chipTextWidth = ceil((chipText as NSString).size(withAttributes: [.font: Self.chipFont]).width)
    }

    // MARK: Layout and drawing

    /// From the left: the tabs, then the chip. From the right: "…", maximise, "+", the state dot.
    /// As the pane narrows, the chip goes first, then the tabs share what is left, then the
    /// maximise button goes (the "…" menu has it too). The dot, "+" and "…" always stay.
    // ponytail: with many tabs in a narrow pane they shrink to slivers; add strip scrolling
    // when someone really keeps that many open.
    override func layout() {
        super.layout()
        let h = bounds.height, side: CGFloat = 24, count = CGFloat(max(items.count, 1))
        /// What the tabs and the chip can use with `buttons` buttons at the right: 4 pt in
        /// front, and behind them 6 + dot 8 + 6 + the buttons (2 pt apart) + 6.
        func space(buttons: CGFloat) -> CGFloat { max(0, bounds.width - 4 - 24 - buttons * (side + 2)) }
        // With one pane there is nothing to zoom, and a dead button is worse than none.
        let showZoom = controller.groups.count > 1 && space(buttons: 3) / count >= Self.tabWidths.lowerBound
        zoomButton.isHidden = !showZoom

        var right = bounds.width - 6
        for button in [moreButton, zoomButton, addButton] where !button.isHidden {
            right -= side
            button.frame = NSRect(x: right, y: ((h - side) / 2).rounded(), width: side, height: side)
            right -= 2
        }
        dotFrame = NSRect(x: right - 4 - 8, y: (h - 8) / 2, width: 8, height: 8)

        let room = space(buttons: showZoom ? 3 : 2), ideal = items.map(\.idealWidth)
        // Too many to fit: the short tabs keep their width and the long ones share the rest.
        var cap = CGFloat.infinity
        if ideal.reduce(0, +) > room {
            var left = room, sharing = count
            for width in ideal.sorted() {
                cap = (left / sharing).rounded(.down)
                if width > cap { break }
                left -= width
                sharing -= 1
            }
        }
        var x: CGFloat = 4
        for (item, width) in zip(items, ideal) {
            item.frame = NSRect(x: x, y: 0, width: min(width, cap), height: h)
            x += min(width, cap)
        }
        // Chip: 8 + glyph 12 + 4 + text + 8, and 8 pt after the last tab.
        let chipWidth = 32 + min(chipTextWidth, Self.maxChipText)
        chipFrame = !chipText.isEmpty && x + 8 + chipWidth <= 4 + room ? NSRect(x: x + 8, y: (h - 20) / 2, width: chipWidth, height: 20) : .zero
    }

    override func draw(_ dirtyRect: NSRect) {
        // The header of the pane with the keyboard is a step brighter.
        (controller.focusedGroup === group ? Palette.headerFocused : Palette.header).setFill()
        bounds.fill()
        Palette.hairline.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        if !chipFrame.isEmpty {
            Palette.chip.setFill()
            NSBezierPath(roundedRect: chipFrame, xRadius: 5, yRadius: 5).fill()
            drawSymbol(chipSource?.branch == nil ? "folder" : "arrow.triangle.branch", size: 10, color: Palette.secondary,
                       centredIn: NSRect(x: chipFrame.minX + 8, y: chipFrame.minY, width: 12, height: chipFrame.height))
            let cut = NSMutableParagraphStyle()
            cut.lineBreakMode = .byTruncatingMiddle
            let look: [NSAttributedString.Key: Any] = [.font: Self.chipFont, .foregroundColor: Palette.secondary, .paragraphStyle: cut]
            let height = (chipText as NSString).size(withAttributes: look).height
            (chipText as NSString).draw(in: NSRect(x: chipFrame.minX + 24, y: (chipFrame.midY - height / 2).rounded(), width: chipFrame.width - 32, height: height),
                                        withAttributes: look)
        }
        if let state {
            state.color.setFill()
            NSBezierPath(ovalIn: dotFrame).fill()
        }
        if let i = dropIndex {
            Palette.accent.setFill()
            let x = i < items.count ? items[i].frame.minX : (items.last?.frame.maxX ?? 4)
            NSRect(x: x - 1, y: 4, width: 2, height: bounds.height - 8).fill()
        }
    }

    private func index(at point: NSPoint) -> Int {
        items.firstIndex { point.x < $0.frame.midX } ?? items.count
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        // A tab of another window is refused, with no marker: moving between windows is not built.
        guard let s = sender.draggingPasteboard.string(forType: tabDragType), let id = UUID(uuidString: s), accepts(id: id) else {
            dropIndex = nil
            return []
        }
        dropIndex = index(at: convert(sender.draggingLocation, from: nil))
        return .move
    }
    /// Whether a dragged tab can be dropped here: only one of this workspace's own.
    func accepts(id: UUID) -> Bool { controller.groups.contains { $0.tabs.contains { $0.id == id } } }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropIndex = nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let at = index(at: convert(sender.draggingLocation, from: nil))
        dropIndex = nil
        guard let s = sender.draggingPasteboard.string(forType: tabDragType), let id = UUID(uuidString: s),
              let tab = controller.groups.flatMap(\.tabs).first(where: { $0.id == id }) else { return false }
        controller.move(tab, to: group, at: at)
        return true
    }
}

@MainActor
final class TabItemView: NSView, NSDraggingSource, NSTextFieldDelegate, ChromeColored, ShortcutHinting {
    let tab: Tab
    unowned let controller: WorkspaceController
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let closeButton = NSButton()
    private var mouseDownPoint: NSPoint?
    /// What the icon shows: the tool, or a dot for a state (1 bell, 2 notification, 3 working).
    private struct IconLook: Equatable { var remote: Bool; var dot: Int; var selected: Bool }
    private var shownIcon: IconLook?
    var isSelected = false
    /// The only tab of its group: it reads as the pane's title (no fill, no underline), and the
    /// group's state is shown by the dot at the right of the header instead of on the tab.
    var isAlone = false
    private var hovered = false { didSet { if hovered != oldValue { showClose() } } }
    /// The title's width in the label, measured when asked for after the title or its font changed.
    private var titleWidth: CGFloat?
    private static let selectedFont = NSFont.systemFont(ofSize: 13, weight: .semibold), plainFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    init(tab: Tab, controller: WorkspaceController) {
        self.tab = tab
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        label.lineBreakMode = .byTruncatingTail
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .medium))
        closeButton.isBordered = false
        closeButton.contentTintColor = Palette.muted
        closeButton.target = self
        closeButton.action = #selector(closeTab)
        applyShortcuts()
        [icon, label, closeButton].forEach { addSubview($0) }
        // .activeAlways: the × must show under the pointer whether or not the window is key.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func closeTab() { controller.close(tab) }

    func applyShortcuts() { closeButton.toolTip = Shortcuts.hint("Close tab", "tab.close") }

    func applyChrome() {
        closeButton.contentTintColor = Palette.muted
        shownIcon = nil // refresh() then tints the icon again; it skips that while nothing changed
        refresh()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    /// The × is always there to click, and for assistive tools. A lone tab reads as the pane's
    /// title, so there it is only drawn under the pointer.
    private func showClose() {
        let alpha: CGFloat = hovered || !isAlone ? 1 : 0
        guard closeButton.alphaValue != alpha else { return }
        closeButton.alphaValue = alpha
        needsLayout = true // a long title uses the ×'s place while the × is not drawn
    }

    /// Wide enough for the whole title: 10 + icon 16 + 6 + title + 6 + × 16 + 6, within `tabWidths`.
    /// Asked for in the strip's layout, so a flood of titles is measured once a frame. In steps
    /// of 8 pt, so a title that animates (a spinner, a counter) does not make the tabs wobble.
    var idealWidth: CGFloat {
        // A label keeps 2 pt free on each side of its text.
        let width = titleWidth ?? ceil(label.attributedStringValue.size().width) + 4
        titleWidth = width
        return min(max(((width + 60) / 8).rounded(.up) * 8, TabStripView.tabWidths.lowerBound), TabStripView.tabWidths.upperBound)
    }

    func refresh() {
        let title = tab.displayTitle, font = isSelected ? Self.selectedFont : Self.plainFont
        if !label.isEditable, label.stringValue != title { // not under the user's typing
            label.stringValue = title
            titleWidth = nil
        }
        if label.font != font {
            label.font = font
            titleWidth = nil
        }
        // Only when it changes: refresh runs on every title change, and a program can send
        // thousands a second. While the tab has something to say (it wants attention, or it is
        // at work), a dot takes the icon's place; both are chosen here, in one place, so a later
        // refresh can't put the icon back over the dot. Attention wins over work.
        // ponytail: a tab squeezed very narrow hides its icon (see layout) and so its dot; the
        // header's own dot and the workspace's row still show it.
        let mark = tab.attention, working = tab.isWorking
        let look = IconLook(remote: tab.showsAsRemote, dot: isAlone ? 0 : mark != .none ? mark.rawValue : working ? 3 : 0, selected: isSelected)
        if look != shownIcon {
            shownIcon = look
            icon.image = look.dot == 0
                ? NSImage(systemSymbolName: look.remote ? "network" : "terminal", accessibilityDescription: look.remote ? "Remote" : nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
                : NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 7, weight: .regular))
            icon.contentTintColor = look.dot == 0 ? (isSelected ? Palette.secondary : Palette.muted) : mark.color ?? Palette.working
        }
        label.textColor = isSelected ? Palette.text : Palette.muted
        showClose()
        setAccessibilityLabel(title + ((mark.label ?? (working ? "working" : nil)).map { ", \($0)" } ?? ""))
        setAccessibilityValue(isSelected)
        needsLayout = true // the × shows or hides with selection on narrow tabs
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        // Squeezed below its narrowest: only the selected tab keeps its × (Cmd+W still closes
        // any), so a click on a cramped tab selects it instead of closing it.
        let hasClose = bounds.width >= TabStripView.tabWidths.lowerBound || isSelected
        closeButton.isHidden = !hasClose
        icon.isHidden = bounds.width < (hasClose ? 54 : 30) // no room for it beside the ×
        icon.frame = NSRect(x: 10, y: (h - 16) / 2, width: 16, height: 16)
        closeButton.frame = NSRect(x: bounds.width - 22, y: (h - 16) / 2, width: 16, height: 16)
        let drawsClose = hasClose && closeButton.alphaValue > 0
        label.frame = NSRect(x: 32, y: ((h - 17) / 2).rounded(), width: max(0, bounds.width - 32 - (drawsClose ? 28 : 6)), height: 17)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected, !isAlone else { return }
        // The tab in front of several: a faint fill and an underline, in the accent when its
        // group has the keyboard.
        TitleBarButton.hoverWash.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 4), xRadius: 5, yRadius: 5).fill()
        (controller.focusedGroup.tabs.contains { $0 === tab } ? Palette.accent : Palette.muted).setFill()
        NSRect(x: 6, y: 1, width: bounds.width - 12, height: 2).fill()
    }

    override func mouseDown(with event: NSEvent) { mouseDownPoint = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        mouseDownPoint = nil
        let item = NSPasteboardItem()
        item.setString(tab.id.uuidString, forType: tabDragType)
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        let image = bitmapImageRepForCachingDisplay(in: bounds).map { rep -> NSImage in
            cacheDisplay(in: bounds, to: rep)
            let img = NSImage(size: bounds.size)
            img.addRepresentation(rep)
            return img
        }
        dragItem.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        // The first click of a double-click has already selected the tab.
        if mouseDownPoint != nil { if event.clickCount == 2 { beginRename() } else { controller.selectTab(tab) } }
        mouseDownPoint = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Rename…", action: #selector(beginRename), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Close Tab", action: #selector(closeTab), keyEquivalent: "").target = self
        return menu
    }

    // MARK: Renaming in place

    /// The tab's label becomes a text field: Return keeps the name, Esc drops it, and an empty
    /// name goes back to the terminal's own title.
    @objc func beginRename() {
        label.isEditable = true
        label.delegate = self
        label.stringValue = tab.displayTitle
        label.textColor = Palette.text
        // Room to type in: a tab titled "~" would leave a field 12 pt wide.
        titleWidth = TabStripView.tabWidths.upperBound
        superview?.needsLayout = true
        superview?.layoutSubtreeIfNeeded()
        window?.makeFirstResponder(label)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        label.abortEditing()
        endRename(save: false, takeKeyboard: true)
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Ended by a key (Return, Tab): the keyboard goes back to this tab's terminal. Ended by a
        // click somewhere else: it stays where the user put it.
        let byKey = (obj.userInfo?["NSTextMovement"] as? Int ?? 0) != NSTextMovement.other.rawValue
        endRename(save: true, takeKeyboard: byKey)
    }

    private func endRename(save: Bool, takeKeyboard: Bool) {
        guard label.isEditable else { return }
        label.isEditable = false
        titleWidth = nil
        superview?.needsLayout = true // back to the width of its title
        if save { controller.rename(tab, to: label.stringValue) }
        refresh()
        // Select, not just focus: Rename… in the menu also works on a tab that is not showing,
        // and the keyboard must never end up in a terminal the user can't see.
        if takeKeyboard { controller.selectTab(tab) }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

/// Two panes with a draggable divider. Keeps the split ratio across window resizes.
@MainActor
final class SplitContainer: NSSplitView, NSSplitViewDelegate {
    let split: Split
    private var applying = false
    /// The user dragged the divider (only then: window resizes and re-tiles keep the ratio).
    var onRatioChange: (() -> Void)?

    /// The two children are added by the caller (after this view is in the window; see rebuild()).
    init(split: Split, frame: NSRect) {
        self.split = split
        super.init(frame: frame)
        isVertical = split.vertical
        dividerStyle = .thin
        delegate = self
        setAccessibilityLabel(split.vertical ? "Side-by-side panes" : "Stacked panes")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var dividerColor: NSColor { Palette.window }
    override var dividerThickness: CGFloat { 8 }

    private var total: CGFloat { (isVertical ? bounds.width : bounds.height) - dividerThickness }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard arrangedSubviews.count == 2, total > 0 else { return super.resizeSubviews(withOldSize: oldSize) }
        // Restore rather than clear: layout() holds the flag across AppKit's own re-tile.
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        let a = (total * split.ratio).rounded()
        let (v1, v2) = (arrangedSubviews[0], arrangedSubviews[1])
        if isVertical {
            v1.frame = NSRect(x: 0, y: 0, width: a, height: bounds.height)
            v2.frame = NSRect(x: a + dividerThickness, y: 0, width: total - a, height: bounds.height)
        } else {
            // NSSplitView is flipped: the first view is on top.
            v1.frame = NSRect(x: 0, y: 0, width: bounds.width, height: a)
            v2.frame = NSRect(x: 0, y: a + dividerThickness, width: bounds.width, height: total - a)
        }
    }

    /// Children are added after this view is in the window, so no frame change follows; apply the
    /// stored ratio on every layout pass too (NSSplitView would otherwise lay them out itself).
    override func layout() {
        // NSSplitView may re-tile here; that is not a divider drag, so don't let it touch the ratio.
        applying = true
        super.layout()
        applying = false
        resizeSubviews(withOldSize: bounds.size)
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // Only a divider drag changes the ratio; window resizes keep it.
        guard !applying, total > 0, arrangedSubviews.count == 2 else { return }
        let a = isVertical ? arrangedSubviews[0].frame.width : arrangedSubviews[0].frame.height
        split.ratio = min(max(a / total, 0.05), 0.95)
        onRatioChange?()
    }

    /// Each side keeps at least 140 pt, or half the space when the container is smaller than that.
    private var minSide: CGFloat { min(140, max(0, total) / 2) }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, minSide)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, total - minSide) // `total` already leaves out the divider
    }

    /// Divider position along the split axis, in this view's coordinates (for tests).
    var dividerPosition: CGFloat { isVertical ? arrangedSubviews[0].frame.maxX : arrangedSubviews[0].frame.maxY }
}
