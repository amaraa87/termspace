import AppKit

/// The band at the top of the window: app mark and name, the workspace switcher, the search pill
/// that opens the command palette, and three icon buttons. The traffic lights float over its
/// first 90 pt, on the same centre line as the controls (see the window's toolbar in TerminalWindow).
/// Plain AppKit with buttons as subviews: the empty parts of a plain view under the transparent
/// title bar still drag the window, which a SwiftUI hosting view would swallow. The one hosting
/// view is the usage icons' button (`usageHost`), sized to its content, so it covers no empty part.
@MainActor
final class TitleBarView: NSView, ShortcutHinting, ChromeColored {
    struct State: Equatable {
        var workspaces: [SidebarItem] = []
        var currentID: UUID?
        var sidebarVisible = true
        var sidebarOnRight = false
        var inspectorVisible = true
        /// The usage icons beside the buttons (none: no room is kept for them).
        var gauges: [UsageGauge] = []
        var usageStyle = AppSettings.UsageStyle.bar
        var usageColor: ThemeColor?
    }

    var state = State() {
        didSet {
            if currentName != switcherButton.text { showWorkspaceName() }
            if state.sidebarVisible != oldValue.sidebarVisible || state.sidebarOnRight != oldValue.sidebarOnRight
                || state.inspectorVisible != oldValue.inspectorVisible { showSidebarState() }
            if state.gauges != oldValue.gauges || state.usageStyle != oldValue.usageStyle || state.usageColor != oldValue.usageColor { showUsage() }
        }
    }

    var onSelectWorkspace: (UUID) -> Void = { _ in }
    var onNewWorkspace: () -> Void = {}
    var onOpenFolder: () -> Void = {}
    var onOpenPalette: () -> Void = {}
    var onToggleSidebar: () -> Void = {}
    var onToggleInspector: () -> Void = {}
    var onNewTerminal: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    var onOpenUsage: () -> Void = {}

    let switcherButton = TitleBarButton(symbol: "cube", trailing: .symbol("chevron.down"))
    let searchButton = TitleBarButton(symbol: "magnifyingglass", trailing: .hint(""))
    let sidebarButton = TitleBarButton(symbol: "sidebar.left")
    /// The inspector sits on the other side from the sidebar, so its symbol is the mirror image.
    let inspectorButton = TitleBarButton(symbol: "sidebar.right")
    let newTabButton = TitleBarButton(symbol: "terminal")
    let settingsButton = TitleBarButton(symbol: "gearshape")
    let usageHost = UsageGaugesHost(rootView: UsageGaugesButton())

    /// The height of the system's title strip with the window's compact toolbar, so the traffic
    /// lights and these controls share a centre line.
    // ponytail: 40 pt and 90 pt are measured on macOS 27 (lights centred 20 pt down, ending at
    // x 72). Read the lights' frame from the window if another macOS puts them elsewhere.
    static let height: CGFloat = 40
    /// Room kept free for the close, minimise and zoom buttons.
    static let trafficLights: CGFloat = 90
    static let controlHeight: CGFloat = 28
    /// Space between neighbours, and between the last icon and the window's edge.
    static let gap: CGFloat = 10
    static let iconSpacing: CGFloat = 8
    static let searchWidths: ClosedRange<CGFloat> = 220...560
    /// A longer workspace name is cut in the middle.
    static let maxSwitcherText: CGFloat = 180

    private static var appName: NSAttributedString {
        NSAttributedString(string: "Termspace", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: Palette.secondary])
    }

    /// Where everything sits right now (for drawing, and for the self-test).
    private(set) var frames = Frames()

    override init(frame: NSRect) {
        super.init(frame: frame)
        switcherButton.brightText = true
        switcherButton.truncation = .byTruncatingMiddle
        switcherButton.setAccessibilityRole(.menuButton)
        searchButton.text = "Search workspaces, commands, or terminals…"
        searchButton.setAccessibilityLabel("Search workspaces, commands, or terminals")
        newTabButton.setAccessibilityLabel("New Tab")
        settingsButton.setAccessibilityLabel("Settings")
        for button in [switcherButton, searchButton, sidebarButton, inspectorButton, newTabButton, settingsButton] {
            button.target = self
            button.action = #selector(clicked(_:))
            addSubview(button)
        }
        addSubview(usageHost)
        showUsage()
        showWorkspaceName()
        applyShortcuts()
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Title bar")
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: State

    private var currentName: String {
        state.workspaces.first { $0.id == state.currentID }?.name ?? "No Workspace"
    }

    func applyChrome() { showUsage() }

    /// The icons in the colours in use now (also called when the colours change).
    func showUsage() {
        usageHost.rootView = UsageGaugesButton(gauges: UsageGaugesView(gauges: state.gauges, style: state.usageStyle, color: state.usageColor, chrome: Palette.current, now: Date()),
                                               open: { [weak self] in self?.onOpenUsage() })
        needsLayout = true // their width changes with what they show
    }

    private func showWorkspaceName() {
        switcherButton.text = currentName
        switcherButton.setAccessibilityLabel("Workspace: \(currentName)")
        needsLayout = true // the pill is as wide as the name
    }

    private func showSidebarState() {
        let title = state.sidebarVisible ? "Hide Sidebar" : "Show Sidebar"
        sidebarButton.symbol = state.sidebarOnRight ? "sidebar.right" : "sidebar.left"
        sidebarButton.toolTip = Shortcuts.hint(title, "sidebar.toggle")
        sidebarButton.setAccessibilityLabel(title)
        let inspector = state.inspectorVisible ? "Hide Inspector" : "Show Inspector"
        inspectorButton.symbol = state.sidebarOnRight ? "sidebar.left" : "sidebar.right"
        inspectorButton.toolTip = Shortcuts.hint(inspector, "inspector.toggle")
        inspectorButton.setAccessibilityLabel(inspector)
    }

    /// The tooltips and the search pill's hint, with the shortcuts as they are now.
    func applyShortcuts() {
        searchButton.hint = Shortcuts.current["palette.toggle"]?.display ?? ""
        searchButton.toolTip = Shortcuts.hint("Search workspaces, commands, or terminals", "palette.toggle")
        newTabButton.toolTip = Shortcuts.hint("New Tab", "tab.new")
        settingsButton.toolTip = "Settings" + (Shortcuts.fixedShortcut("Settings…").map { " (\($0.display))" } ?? "")
        showSidebarState()
        needsLayout = true // the pill without its text is as wide as its hint
    }

    // MARK: Clicks

    @objc private func clicked(_ sender: NSButton) {
        switch sender {
        case switcherButton: showSwitcherMenu()
        case searchButton: onOpenPalette()
        case sidebarButton: onToggleSidebar()
        case inspectorButton: onToggleInspector()
        case newTabButton: onNewTerminal()
        case settingsButton: onOpenSettings()
        default: break
        }
    }

    /// Every workspace (the current one ticked), then "New Workspace" and "Open Folder…".
    /// Built for each click, so there is no second list to keep in step. The items carry no key
    /// equivalents: the main menu owns the real shortcuts, and a second owner would compete for them.
    func makeSwitcherMenu() -> NSMenu {
        let menu = NSMenu()
        for workspace in state.workspaces {
            let item = NSMenuItem(title: workspace.name, action: #selector(pickWorkspace(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = workspace.id
            item.state = workspace.id == state.currentID ? .on : .off
            menu.addItem(item)
        }
        if !state.workspaces.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: "New Workspace", action: #selector(pickNewWorkspace), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open Folder…", action: #selector(pickOpenFolder), keyEquivalent: "").target = self
        return menu
    }

    // ponytail: the menu opens when the mouse button comes up, not on the press like a native
    // pop-up button, so press-drag-release does not pick an item. That needs a mouseDown override.
    private func showSwitcherMenu() {
        let menu = makeSwitcherMenu()
        menu.minimumWidth = switcherButton.bounds.width
        // NSButton counts y downwards: this point is 4 pt under the pill's left corner.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: switcherButton.bounds.height + 4), in: switcherButton)
        switcherButton.syncHover()
    }

    @objc private func pickWorkspace(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { onSelectWorkspace(id) }
    }
    @objc private func pickNewWorkspace() { onNewWorkspace() }
    @objc private func pickOpenFolder() { onOpenFolder() }

    // MARK: Dragging the window

    /// True for a point (in window coordinates) under the system's own title strip. With the
    /// window's compact toolbar the strip is as high as this band (40 pt on macOS 27) and drags
    /// the window by itself; where it is shorter, the part of the band below it does not.
    static func isBelowTitleStrip(_ point: NSPoint, in window: NSWindow) -> Bool {
        point.y < window.contentLayoutRect.maxY
    }

    /// A press on an empty part of the band below the strip starts the same window drag, so the
    /// whole band moves the window. Inside the strip nothing changes: the system handles it.
    // ponytail: a double-click below the strip does not zoom the window like the strip does.
    // Read the user's double-click setting and call zoom or miniaturize if anyone misses it.
    override func mouseDown(with event: NSEvent) {
        guard let window, Self.isBelowTitleStrip(event.locationInWindow, in: window) else { return super.mouseDown(with: event) }
        window.performDrag(with: event)
    }
    /// Like the strip, that part also moves a window that is not the key one on the first press.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Layout

    struct Frames: Equatable {
        var mark = NSRect.zero
        /// nil = the window is too narrow for the app name.
        var name: NSRect?
        var switcher = NSRect.zero
        var search = NSRect.zero
        /// false = the search pill is down to its icon and "⌘/".
        var searchShowsText = true
        /// Sidebar toggle, inspector toggle, new tab, settings.
        var icons: [NSRect] = []
        /// The usage icons, just before the buttons. nil: none, or no room for them.
        var usage: NSRect?
    }

    /// Where everything goes in a bar of `size`. As the bar narrows:
    /// 1. the search pill, centred in the window, shrinks from 560 to 220 pt;
    /// 2. the app name goes, which gives the pill room again;
    /// 3. the pill leaves the centre and stays 220 pt wide between its neighbours;
    /// 4. the pill drops its text and keeps the icon and "⌘/";
    /// 5. only then the switcher gets narrower. The four icons never move or shrink.
    /// Usage icons `usageWidth` wide go before the buttons as long as, with them there, the pill
    /// keeps its text and the app name is still there if it would be without them: they go first.
    static func frames(in size: NSSize, nameWidth: CGFloat, switcherWidth: CGFloat, searchCompactWidth: CGFloat, usageWidth: CGFloat = 0) -> Frames {
        let without = frames(in: size, nameWidth: nameWidth, switcherWidth: switcherWidth, searchCompactWidth: searchCompactWidth, reserve: 0)
        if usageWidth > 0 {
            var f = frames(in: size, nameWidth: nameWidth, switcherWidth: switcherWidth, searchCompactWidth: searchCompactWidth, reserve: usageWidth + gap)
            if f.searchShowsText, (f.name != nil) == (without.name != nil), let last = f.icons.first {
                f.usage = NSRect(x: (last.minX - gap - usageWidth).rounded(), y: last.minY, width: usageWidth.rounded(.up), height: last.height)
                return f
            }
        }
        return without
    }

    private static func frames(in size: NSSize, nameWidth: CGFloat, switcherWidth: CGFloat, searchCompactWidth: CGFloat, reserve: CGFloat) -> Frames {
        let side = controlHeight, y = ((size.height - side) / 2).rounded()
        // Whole points, so hairlines and symbols stay sharp.
        func rect(_ x: CGFloat, _ width: CGFloat) -> NSRect { NSRect(x: x.rounded(), y: y, width: width.rounded(), height: side) }
        var f = Frames()
        let iconsX = size.width - gap - 4 * side - 3 * iconSpacing
        f.icons = (0..<4).map { rect(iconsX + CGFloat($0) * (side + iconSpacing), side) }
        f.mark = rect(trafficLights, 18)
        let searchEnd = iconsX - gap - reserve

        /// The switcher with or without the app name before it, and how wide a search pill
        /// centred in the window could then be.
        func left(named: Bool) -> (switcher: NSRect, centred: CGFloat) {
            let x = f.mark.maxX + (named ? 6 + nameWidth : 0) + gap
            let width = max(0, min(switcherWidth, searchEnd - searchCompactWidth - gap - x))
            return (rect(x, width), 2 * min(size.width / 2 - (x + width + gap), searchEnd - size.width / 2))
        }
        var (switcher, centred) = left(named: true)
        if centred >= searchWidths.lowerBound {
            f.name = rect(f.mark.maxX + 6, nameWidth)
        } else {
            (switcher, centred) = left(named: false)
        }
        f.switcher = switcher

        let searchStart = switcher.maxX + gap
        f.searchShowsText = searchEnd - searchStart >= searchWidths.lowerBound
        let width = f.searchShowsText ? min(max(centred, searchWidths.lowerBound), searchWidths.upperBound) : searchCompactWidth
        // As near the window's centre as the neighbours allow.
        f.search = rect(min(max((size.width - width) / 2, searchStart), searchEnd - width), width)
        return f
    }

    override func layout() {
        super.layout()
        frames = Self.frames(in: bounds.size, nameWidth: ceil(Self.appName.size().width),
                             switcherWidth: switcherButton.width(maxText: Self.maxSwitcherText),
                             searchCompactWidth: searchButton.compactWidth,
                             usageWidth: state.gauges.isEmpty ? 0 : ceil(usageHost.intrinsicContentSize.width))
        usageHost.isHidden = frames.usage == nil
        usageHost.frame = frames.usage ?? .zero
        switcherButton.frame = frames.switcher
        searchButton.frame = frames.search
        searchButton.textHidden = !frames.searchShowsText
        for (button, frame) in zip([sidebarButton, inspectorButton, newTabButton, settingsButton], frames.icons) { button.frame = frame }
        needsDisplay = true // the mark and the name are drawn below, and the name comes and goes
    }

    /// The mark and the name are drawn, not subviews: a label here could take the mouse-down
    /// that should drag the window.
    override func draw(_ dirtyRect: NSRect) {
        drawSymbol("rectangle.split.2x1", size: 15, color: Palette.secondary, centredIn: frames.mark)
        if let name = frames.name {
            Self.appName.draw(at: NSPoint(x: name.minX, y: (name.midY - Self.appName.size().height / 2).rounded()))
        }
        Palette.hairline.setFill()
        // A short line between the app's name and the switcher, in the middle of their gap.
        NSRect(x: frames.switcher.minX - Self.gap / 2, y: bounds.midY - 8, width: 1, height: 16).fill()
        // The band's lower edge, across the window.
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

/// A control of the title bar or of a pane's header that draws itself: an SF Symbol, and for a
/// pill also a text and something at its right end. It never takes the keyboard, so a click
/// leaves it with the terminal.
@MainActor
final class TitleBarButton: NSButton {
    /// What sits at the right end of a pill.
    enum Trailing { case symbol(String), hint(String) }

    var symbol: String { didSet { if symbol != oldValue { needsDisplay = true } } }
    var text = "" { didSet { if text != oldValue { needsDisplay = true } } }
    /// The pill is too narrow for its text: only the symbol and the trailing item are drawn.
    var textHidden = false { didSet { if textHidden != oldValue { needsDisplay = true } } }
    /// The text in `Palette.text`, not the muted grey. A flag, not a colour: the palette can change.
    var brightText = false
    private var textColor: NSColor { brightText ? Palette.text : Palette.muted }
    var truncation = NSLineBreakMode.byTruncatingTail
    private var trailing: Trailing?
    /// The hint at the right end of a pill made with one. "" = the shortcut it stood for is gone.
    var hint: String {
        get { if case .hint(let hint) = trailing { hint } else { "" } }
        set { if case .hint(let old) = trailing, old != newValue { trailing = .hint(newValue); needsDisplay = true } }
    }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    /// Point size of a bare icon's symbol.
    var symbolSize: CGFloat = 15

    /// Not in Palette: a faint wash under the pointer, like the sidebar's row hover. White on
    /// dark surfaces, black on light ones.
    static var hoverWash: NSColor { (Palette.isDark ? NSColor.white : .black).withAlphaComponent(0.06) }
    static var pressedWash: NSColor { (Palette.isDark ? NSColor.white : .black).withAlphaComponent(0.12) }
    private static let inset: CGFloat = 9, symbolBox: CGFloat = 16, spacing: CGFloat = 6
    private static var hintAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: Palette.muted]
    }

    /// With `trailing` it is a pill (filled, bordered, symbol + text + trailing item); without,
    /// a bare icon that only lights up under the pointer.
    init(symbol: String, trailing: Trailing? = nil) {
        self.symbol = symbol
        self.trailing = trailing
        super.init(frame: .zero)
        title = "" // nothing for assistive tools to read but the label the owner sets
        isBordered = false
        refusesFirstResponder = true
        // .activeAlways: the highlight must not depend on the window being key.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Assistive tools are handed the button's cell, not the button, and the cell does not pick up
    /// a label set here by itself. So the label goes to both.
    override func setAccessibilityLabel(_ accessibilityLabel: String?) {
        super.setAccessibilityLabel(accessibilityLabel)
        cell?.setAccessibilityLabel(accessibilityLabel)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    /// After a menu: it tracked the mouse itself, so no "exited" arrived. Ask where the pointer is.
    func syncHover() {
        hovered = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    private var textAttributes: [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = truncation
        return [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: textColor, .paragraphStyle: style]
    }

    private var trailingWidth: CGFloat {
        switch trailing {
        case .symbol: 10
        case .hint(let hint): ceil((hint as NSString).size(withAttributes: Self.hintAttributes).width)
        case nil: 0
        }
    }

    /// The pill's width without its text: symbol and trailing item only.
    var compactWidth: CGFloat { 2 * Self.inset + Self.symbolBox + Self.spacing + trailingWidth }

    /// The pill's width with its text, of which at most `maxText` points are shown.
    func width(maxText: CGFloat) -> CGFloat {
        compactWidth + Self.spacing + min(ceil((text as NSString).size(withAttributes: textAttributes).width), maxText)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if trailing != nil { Palette.activeTab.setFill(); shape.fill() }
        if isHighlighted || hovered { (isHighlighted ? Self.pressedWash : Self.hoverWash).setFill(); shape.fill() }
        guard let trailing else {
            drawSymbol(symbol, size: symbolSize, color: hovered ? Palette.text : Palette.secondary, centredIn: bounds)
            return
        }
        Palette.hairline.setStroke()
        shape.stroke()

        var left = Self.inset, right = bounds.width - Self.inset - trailingWidth
        drawSymbol(symbol, size: 13, color: Palette.muted, centredIn: NSRect(x: left, y: 0, width: Self.symbolBox, height: bounds.height))
        left += Self.symbolBox + Self.spacing
        switch trailing {
        case .symbol(let name):
            drawSymbol(name, size: 9, color: Palette.muted, centredIn: NSRect(x: right, y: 0, width: trailingWidth, height: bounds.height))
        case .hint(let hint):
            let size = (hint as NSString).size(withAttributes: Self.hintAttributes)
            (hint as NSString).draw(at: NSPoint(x: right, y: ((bounds.height - size.height) / 2).rounded()), withAttributes: Self.hintAttributes)
        }
        right -= Self.spacing
        guard !textHidden, right > left else { return }
        let height = (text as NSString).size(withAttributes: textAttributes).height
        (text as NSString).draw(in: NSRect(x: left, y: ((bounds.height - height) / 2).rounded(), width: right - left, height: height),
                                withAttributes: textAttributes)
    }
}

extension NSView {
    /// Draws an SF Symbol in one colour in the middle of `rect`. For views that draw themselves,
    /// so there is no image view to tint it.
    func drawSymbol(_ name: String, size: CGFloat, color: NSColor, centredIn rect: NSRect) {
        let look = NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(look) else { return }
        let box = NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                         width: image.size.width, height: image.size.height)
        image.draw(in: backingAlignedRect(box, options: .alignAllEdgesNearest))
    }
}
