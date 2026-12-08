import AppKit

/// One thing the palette can run: a workspace to switch to, a terminal to show, or a command.
struct PaletteCommand: Identifiable {
    let id: String
    var title: String
    var subtitle: String?
    /// SF Symbol name.
    var symbol: String
    /// Shown at the right of the row, for example "⌘T". Display only.
    var shortcut: String?
    /// Extra words to find it by. Never shown.
    var keywords: [String]
    var run: @MainActor () -> Void
}

/// Filters and orders commands for what the user typed. Pure: same input, same output.
enum PaletteSearch {
    /// Empty query = everything, in the given order. Otherwise only commands whose title,
    /// subtitle or a keyword contains the query's letters in order, best match first:
    /// any title match is above any subtitle/keyword match, and within each of those
    /// start of the text > start of a word > inside a word > letters spread out.
    /// Equal matches keep the given order.
    static func rank(_ commands: [PaletteCommand], query: String) -> [PaletteCommand] {
        let q = Array(fold(query.trimmingCharacters(in: .whitespacesAndNewlines)))
        guard !q.isEmpty else { return commands }
        return commands.enumerated()
            .map { (offset: $0.offset, command: $0.element, score: score($0.element, q)) }
            .filter { $0.score > 0 }
            .sorted { ($1.score, $0.offset) < ($0.score, $1.offset) }
            .map(\.command)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func score(_ command: PaletteCommand, _ q: [Character]) -> Int {
        let title = quality(q, in: command.title)
        if title > 0 { return 4 + title } // 4 = above the best subtitle/keyword match
        return (command.keywords + [command.subtitle ?? ""]).map { quality(q, in: $0) }.max() ?? 0
    }

    /// 4 = `text` starts with the query, 3 = a word in it does, 2 = the query is inside a word,
    /// 1 = its letters appear in order with gaps, 0 = no match.
    private static func quality(_ q: [Character], in text: String) -> Int {
        let t = Array(fold(text))
        guard q.count <= t.count else { return 0 }
        var best = 0
        for i in 0...(t.count - q.count) where t[i..<(i + q.count)].elementsEqual(q) {
            if i == 0 { return 4 }
            best = max(best, t[i - 1].isLetter || t[i - 1].isNumber ? 2 : 3)
        }
        if best > 0 { return best }
        var left = q[...]
        for c in t where c == left.first { left = left.dropFirst() }
        return left.isEmpty ? 1 : 0
    }

    /// Checks `rank` against a small fixed list. Returns what failed; empty = all good.
    static func selfCheck() -> [String] {
        func command(_ title: String, subtitle: String? = nil, keywords: [String] = []) -> PaletteCommand {
            PaletteCommand(id: title, title: title, subtitle: subtitle, symbol: "command", shortcut: nil, keywords: keywords, run: {})
        }
        // For "tab": no match, word start, inside a word, title start, spread out, keyword only, no match.
        let list = [command("Split Right"), command("New Tab"), command("Stable Build"), command("Table View"),
                    command("Terminal Bell"), command("Zoom", keywords: ["tab"]), command("Café", subtitle: "~/code/termspace")]
        func titles(_ query: String, _ commands: [PaletteCommand] = list) -> [String] { rank(commands, query: query).map(\.title) }
        let tab = titles("tab")
        func before(_ a: String, _ b: String) -> Bool {
            guard let i = tab.firstIndex(of: a), let j = tab.firstIndex(of: b) else { return false }
            return i < j
        }
        let checks: [(String, Bool)] = [
            ("an empty query keeps every command in order", titles("") == list.map(\.title)),
            ("a query of spaces counts as empty", titles("  ") == list.map(\.title)),
            ("commands that don't match are dropped", tab.count == 5 && titles("qqq").isEmpty),
            ("the start of the title beats the start of a word", before("Table View", "New Tab")),
            ("the start of a word beats the inside of a word", before("New Tab", "Stable Build")),
            ("letters together beat letters spread out", before("Stable Build", "Terminal Bell")),
            ("any title match beats a keyword match", before("Terminal Bell", "Zoom")),
            ("upper and lower case are the same", titles("SPLIT r") == ["Split Right"]),
            ("accents are ignored both ways", titles("cafe") == ["Café"] && titles("splít") == ["Split Right"]),
            ("the subtitle is searched", titles("termspace") == ["Café"]),
            ("equal matches keep the given order", titles("t").prefix(2) == ["Table View", "Terminal Bell"]
                && titles("t", list.reversed()).prefix(2) == ["Terminal Bell", "Table View"]),
        ]
        return checks.filter { !$0.1 }.map(\.0)
    }
}

/// The command palette: a small panel over the window with a search field and a list of results.
/// While it is open it has the keyboard; when it closes, `onClose` lets the app give the keyboard
/// back to the terminal.
@MainActor
final class CommandPaletteController: NSObject, NSTextFieldDelegate {
    /// Asked each time the palette opens, so the list is always current.
    var commands: () -> [PaletteCommand] = { [] }
    /// The palette has closed (for any reason).
    var onClose: () -> Void = {}
    private(set) var isOpen = false
    /// What the list shows now, best match first. Empty while closed.
    private(set) var results: [PaletteCommand] = []
    private(set) var selectedIndex = 0

    let panel = PalettePanel(contentRect: NSRect(x: 0, y: 0, width: CommandPaletteController.width, height: 120), styleMask: .borderless, backing: .buffered, defer: true)
    let field = NSTextField()
    let list = PaletteListView()
    private let icon = NSImageView()
    private let line = NSView()
    private let scroll = NSScrollView()
    private let parent: NSWindow
    private var all: [PaletteCommand] = []
    private var clickMonitor: Any?

    static let width: CGFloat = 620
    /// From the parent window's top edge down to the panel's.
    static let topOffset: CGFloat = 90
    /// The search row, with the hairline under it.
    static let headerHeight: CGFloat = 46
    static let maxRows = 9

    /// Where the panel goes (screen coordinates) for a parent window frame and a number of results.
    static func frame(in parent: NSRect, rows: Int) -> NSRect {
        let width = min(Self.width, parent.width - 40)
        let chrome = headerHeight + 2 * PaletteListView.pad
        // A short window shows fewer rows, so the panel never hangs below it.
        let fit = Int((parent.height - topOffset - chrome - 20) / PaletteListView.rowHeight)
        let height = chrome + CGFloat(max(1, min(rows, maxRows, fit))) * PaletteListView.rowHeight
        return NSRect(x: (parent.midX - width / 2).rounded(), y: parent.maxY - topOffset - height, width: width, height: height)
    }

    init(parent: NSWindow) {
        self.parent = parent
        super.init()
        // Clear window, rounded content: the window's shadow then follows the rounded shape.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // A panel normally hides while its app is in the background. This one shows either way.
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.appearance = parent.appearance // the app keeps the two the same (AppDelegate.applyChrome)
        panel.title = "Command Palette" // never drawn (no title bar); VoiceOver reads it
        panel.onResignKey = { [weak self] in self?.close() }

        let size = panel.frame.size, top = size.height - Self.headerHeight
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.borderWidth = 1
        content.layer?.cornerRadius = 10
        content.layer?.masksToBounds = true
        panel.contentView = content

        // The search row stays at the top and the list fills the rest: the panel's height
        // changes with the number of results, and these masks keep everything in place.
        icon.frame = NSRect(x: 16, y: top + (Self.headerHeight - 16) / 2, width: 16, height: 16)
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        icon.autoresizingMask = [.minYMargin]
        icon.setAccessibilityElement(false)

        field.frame = NSRect(x: 42, y: top + (Self.headerHeight - 20) / 2, width: size.width - 58, height: 20)
        field.autoresizingMask = [.width, .minYMargin]
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15)
        // A long query scrolls sideways instead of wrapping out of the row.
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Search workspaces, commands, or terminals")

        line.frame = NSRect(x: 0, y: top, width: size.width, height: 1)
        line.wantsLayer = true
        line.autoresizingMask = [.width, .minYMargin]

        scroll.frame = NSRect(x: 0, y: 0, width: size.width, height: top)
        scroll.autoresizingMask = [.width, .height]
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay // the other style would take its width from the rows
        scroll.documentView = list
        list.onHover = { [weak self] index in self?.hover(index) }
        [icon, field, line, scroll].forEach { content.addSubview($0) }
        applyChrome()
    }

    /// Takes the app's colours as they are now. Called again whenever they change.
    func applyChrome() {
        let content = panel.contentView
        content?.layer?.backgroundColor = Palette.strip.cgColor
        content?.layer?.borderColor = Palette.hairline.cgColor
        icon.contentTintColor = Palette.muted
        field.textColor = Palette.text
        field.placeholderAttributedString = NSAttributedString(
            string: "Search workspaces, commands, or terminals…",
            attributes: [.foregroundColor: Palette.muted, .font: NSFont.systemFont(ofSize: 15)])
        line.layer?.backgroundColor = Palette.hairline.cgColor
        content?.chromeChanged()
        // ponytail: a row keeps the colours it was made with, so an open list is made again and
        // its selection goes back to the first row. It only happens when the Mac switches
        // between light and dark while the palette is open; recolour the rows in place if that
        // ever annoys.
        if isOpen { refilter() }
    }

    /// What is typed in the search field. Setting it filters exactly like typing.
    var query: String {
        get { field.stringValue }
        set {
            field.stringValue = newValue
            // Setting the text selects all of it; put the caret at the end, as after typing.
            field.currentEditor()?.selectedRange = NSRange(location: (newValue as NSString).length, length: 0)
            refilter()
        }
    }

    func toggle() { if isOpen { close() } else { show() } }

    func show() {
        // Not while a sheet is up: the window is asking a question, and its answer comes first.
        guard !isOpen, parent.attachedSheet == nil else { return }
        isOpen = true
        all = commands()
        field.stringValue = ""
        // Same level as its window: a child at another level would be stacked with other apps' windows.
        panel.level = parent.level
        refilter()
        // A child window moves with its parent and stays in front of it.
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil) // also in front of Settings, which may lie over this spot
        panel.makeKey()
        panel.makeFirstResponder(field)
        // A click anywhere else closes the palette. The click still goes where it was aimed.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if let self, event.window !== self.panel { self.close() }
            return event
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false // first: hiding the panel makes it lose the keyboard, which lands here again
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        let hadKeyboard = panel.isKeyWindow
        panel.makeFirstResponder(nil) // the field stops editing
        parent.removeChildWindow(panel)
        panel.orderOut(nil)
        // Commands hold on to tabs and workspaces. Keep none while closed, so a closed one can go away.
        all = []
        results = []
        selectedIndex = 0
        list.show([], width: list.frame.width) { _ in }
        // Hand the keyboard back to our window, unless another window already took it.
        if hadKeyboard { parent.makeKey() }
        onClose()
    }

    /// Moves the selection by `delta` rows, wrapping at both ends.
    func moveSelection(_ delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = ((selectedIndex + delta) % results.count + results.count) % results.count
        showSelection()
        let row = list.rows[selectedIndex]
        row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -PaletteListView.pad))
        // VoiceOver stays in the search field, so say which result the arrow keys landed on.
        // (Announcements are posted for the application, not for a view.)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: results[selectedIndex].title, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func runSelected() {
        if results.indices.contains(selectedIndex) { run(results[selectedIndex]) }
    }

    /// Closes first, then runs: a command that focuses a terminal or opens a sheet must not find
    /// the palette still holding the keyboard.
    private func run(_ command: PaletteCommand) {
        close()
        command.run()
    }

    private func hover(_ index: Int) {
        guard results.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        showSelection()
    }

    private func showSelection() {
        for (i, row) in list.rows.enumerated() { row.isSelected = i == selectedIndex }
    }

    // ponytail: every keystroke rebuilds every row view, about 0.15 ms each (measured: 600
    // commands take 0.1 s a keystroke). Fine for the couple of hundred an app like this has;
    // reuse rows (or use a table) if the list grows past that.
    private func refilter() {
        results = PaletteSearch.rank(all, query: field.stringValue)
        selectedIndex = 0
        panel.setFrame(Self.frame(in: parent.frame, rows: results.count), display: true)
        panel.invalidateShadow() // the shadow is cut to the content's shape, which just changed
        list.show(results, width: scroll.contentSize.width) { [weak self] command in self?.run(command) }
        list.scroll(.zero) // the first row is selected again, so show it
        showSelection()
    }

    // MARK: The search field's keys

    func controlTextDidChange(_ obj: Notification) { refilter() }

    /// ↑ ↓ (and ⌃P ⌃N, which macOS turns into the same commands), Tab, Return and Esc. Handled
    /// here, not in keyDown, so an input method composing text still gets these keys first.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)): moveSelection(-1)
        // Tab would otherwise end editing and leave the palette without the keyboard.
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)): moveSelection(1)
        case #selector(NSResponder.insertNewline(_:)): runSelected()
        case #selector(NSResponder.cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
}

/// A panel without a title bar can't take the keyboard unless it says it can.
@MainActor
final class PalettePanel: NSPanel {
    /// The panel had the keyboard and lost it (the user went to another window or app).
    var onResignKey: (() -> Void)?
    private var hadKey = false

    override var canBecomeKey: Bool { true }

    override func becomeKey() {
        super.becomeKey()
        hadKey = true
    }

    override func resignKey() {
        super.resignKey()
        // Only after really having had it: a panel shown while the app is in the background
        // never gets the keyboard, and must not close itself over that.
        if hadKey { hadKey = false; onResignKey?() }
    }
}

/// The result rows, top to bottom. With no results it shows one muted line instead.
@MainActor
final class PaletteListView: NSView, ChromeColored {
    static let rowHeight: CGFloat = 34
    /// Space around the rows, on all four sides.
    static let pad: CGFloat = 6
    private(set) var rows: [PaletteRowView] = []
    /// The pointer moved over row `index` (which may be past the last row).
    var onHover: ((Int) -> Void)?
    private let empty = NSTextField(labelWithString: "No matches")

    override init(frame: NSRect) {
        super.init(frame: frame)
        empty.font = .systemFont(ofSize: 13)
        applyChrome()
        addSubview(empty)
        // Pointer moves, not enter/exit: when the arrow keys scroll the list under a pointer that
        // is standing still, the selection must stay with the keys. Tracked in any window state,
        // so hover works before the panel has the keyboard.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityRole(.list)
        setAccessibilityLabel("Results")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func applyChrome() { empty.textColor = Palette.muted }

    /// Replaces the rows. `run` is called with a row's command when the row is clicked.
    func show(_ commands: [PaletteCommand], width: CGFloat, run: @escaping (PaletteCommand) -> Void) {
        rows.forEach { $0.removeFromSuperview() }
        rows = commands.enumerated().map { i, command in
            let row = PaletteRowView(command: command)
            row.frame = NSRect(x: Self.pad, y: Self.pad + CGFloat(i) * Self.rowHeight, width: width - 2 * Self.pad, height: Self.rowHeight)
            row.onRun = { run(command) }
            addSubview(row)
            return row
        }
        empty.isHidden = !rows.isEmpty
        empty.frame = NSRect(x: Self.pad + 10, y: Self.pad + (Self.rowHeight - 16) / 2, width: max(0, width - 2 * Self.pad - 20), height: 16)
        setFrameSize(NSSize(width: width, height: 2 * Self.pad + CGFloat(max(rows.count, 1)) * Self.rowHeight))
    }

    /// The row under `point` (this view's coordinates). Not range-checked.
    static func rowIndex(at point: NSPoint) -> Int { Int(((point.y - pad) / rowHeight).rounded(.down)) }

    override func mouseMoved(with event: NSEvent) {
        onHover?(Self.rowIndex(at: convert(event.locationInWindow, from: nil)))
    }
}

/// One result: symbol, title, muted subtitle, and the shortcut at the right.
@MainActor
final class PaletteRowView: NSView {
    let command: PaletteCommand
    var onRun: (() -> Void)?
    var isSelected = false {
        didSet {
            // As every selected row: the active surface with a 1 pt accent border.
            layer?.backgroundColor = isSelected ? Palette.activeSurface.cgColor : nil
            layer?.borderColor = Palette.accent.cgColor
            layer?.borderWidth = isSelected ? 1 : 0
            icon.contentTintColor = isSelected ? Palette.accent : Palette.muted
            setAccessibilitySelected(isSelected)
        }
    }
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let shortcut = NSTextField(labelWithString: "")

    init(command: PaletteCommand) {
        self.command = command
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        icon.image = NSImage(systemSymbolName: command.symbol, accessibilityDescription: nil)
        icon.contentTintColor = Palette.muted
        // Title and subtitle are one label, so a long pair is cut off once, at the end.
        let text = NSMutableAttributedString(string: command.title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: Palette.text])
        if let subtitle = command.subtitle, !subtitle.isEmpty {
            text.append(NSAttributedString(string: "   " + subtitle, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: Palette.muted]))
        }
        // The label's own line-break setting is ignored for styled text, so the style carries it.
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: cut, range: NSRange(location: 0, length: text.length))
        label.attributedStringValue = text
        shortcut.stringValue = command.shortcut ?? ""
        shortcut.font = .systemFont(ofSize: 12)
        shortcut.textColor = Palette.muted
        shortcut.sizeToFit()
        [icon, label, shortcut].forEach { addSubview($0) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel([command.title, command.subtitle, command.shortcut].compactMap { $0 }.joined(separator: ", "))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 10, y: (h - 16) / 2, width: 16, height: 16)
        let w = shortcut.frame.width // its text's width, from sizeToFit
        shortcut.frame = NSRect(x: bounds.width - 10 - w, y: (h - 16) / 2, width: w, height: 16)
        label.frame = NSRect(x: 36, y: (h - 18) / 2, width: max(0, shortcut.frame.minX - 8 - 36), height: 18)
    }

    /// The whole row is one click target; the labels and the icon inside take no clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    /// A click works on the first try even when the panel does not have the keyboard.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Taken here (not passed on) so the matching mouse-up comes to this row.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onRun?() }
    }
    override func accessibilityPerformPress() -> Bool {
        onRun?()
        return true
    }
}
