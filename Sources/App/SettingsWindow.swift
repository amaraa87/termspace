import AppKit
import SwiftUI

/// The Settings window's panes, in the order of the tabs along its top. Shortcuts has a view of
/// its own (SettingsShortcuts.swift); `SettingsView` draws the others (Tools through `ToolsPane`).
enum SettingsPane: String, CaseIterable {
    case appearance, terminal, shortcuts, aiTools, tools, about

    var title: String {
        switch self {
        case .appearance: "Appearance"
        case .terminal: "Terminal"
        case .shortcuts: "Shortcuts"
        case .aiTools: "AI Tools"
        case .tools: "Claude Tools"
        case .about: "About"
        }
    }

    /// The SF Symbol on the pane's tab.
    var symbol: String {
        switch self {
        case .appearance: "paintpalette"
        case .terminal: "terminal"
        case .shortcuts: "keyboard"
        case .aiTools: "sparkles"
        case .tools: "wrench.and.screwdriver"
        case .about: "info.circle"
        }
    }

    /// The pane's height under the tabs. The window takes it when the pane is shown, like the
    /// Settings window of a Mac app, but never more than the screen has room for: then Terminal,
    /// Shortcuts and AI Tools scroll, and Appearance's theme grid shows fewer rows. A row added
    /// later is never out of reach, but it is in sight without scrolling only once this number grows.
    // ponytail: heights tuned by hand from the pictures; measure each pane's fittingSize instead
    // if panes start changing often.
    var height: CGFloat {
        switch self {
        case .appearance: 650
        case .terminal: 620
        case .shortcuts: 560
        case .aiTools: 300
        case .tools: 620
        case .about: 470
        }
    }
}

/// The Settings window's Appearance, Terminal and AI Tools panes. A plain function of what it is
/// given, like the sidebar: every control reports its edit through `apply`, and the controller
/// answers with a new value.
struct SettingsView: View {
    var settings = AppSettings()
    /// What the theme picker offers, built-in theme first. Empty until the window is first shown.
    var darkThemes: [ThemePreview] = []
    var lightThemes: [ThemePreview] = []
    /// Installed fixed-width font families.
    var fonts: [String] = []
    /// The pane on show. On `.shortcuts` this view is out of the window (that pane has a view of
    /// its own) and draws Appearance.
    var pane = SettingsPane.appearance
    /// The list the theme picker shows: the light themes (true) or the dark ones. nil = the one
    /// the window wears right now.
    var lightSide: Bool?
    var showSide: (Bool) -> Void = { _ in }
    var apply: ((inout AppSettings) -> Void) -> Void = { _ in }
    /// The Tools pane's list and pins (`ToolsPane`).
    var tools = ToolsPane()

    @State private var search = ""
    @Environment(\.colorScheme) private var scheme

    static let width: CGFloat = 640
    /// Space around a pane, and between its sections.
    static let padding: CGFloat = 20
    static let sectionGap: CGFloat = 18
    /// A row's inner margin on a card, and its least height (controls of every kind line up).
    static let rowInset: CGFloat = 12
    static let rowHeight: CGFloat = 40
    /// The theme picker's card: its inner margin, and the height of its scrolling grid (less only
    /// in a window the screen made shorter than its pane). The grid is the last thing in the
    /// Appearance pane, so it sits at a fixed place from the bottom. Its edge falls between the
    /// "Aa" and the sample words of the fourth row, so no line of text is cut through.
    static let cardInset: CGFloat = 12
    static let gridHeight: CGFloat = 310
    /// Space around the grid, so the ring of a selected swatch at the edge is not cut off.
    static let gridInset: CGFloat = 4
    static let swatchHeight: CGFloat = 60
    static let nameHeight: CGFloat = 14
    static let nameGap: CGFloat = 5
    static let cellSpacing: CGFloat = 12
    static let columnCount = 3
    static let columns = Array(repeating: GridItem(.flexible(), spacing: cellSpacing), count: columnCount)
    static let fontMenuMaxWidth: CGFloat = 240

    /// The middle of swatch `index` in the theme picker, measured from the bottom-left corner of
    /// the window's content, before any scrolling, in a window as tall as its pane (for the self-test).
    static func swatchCenter(index: Int) -> CGPoint {
        let columns = CGFloat(columnCount)
        let cell = (width - 2 * (padding + cardInset + gridInset) - (columns - 1) * cellSpacing) / columns
        let row = swatchHeight + nameGap + nameHeight + cellSpacing
        return CGPoint(x: padding + cardInset + gridInset + CGFloat(index % columnCount) * (cell + cellSpacing) + cell / 2,
                       y: padding + cardInset + gridHeight - gridInset - CGFloat(index / columnCount) * row - swatchHeight / 2)
    }

    /// Where an untouched selection colour starts when it is switched from Theme to Custom.
    static var selectionStart: (background: ThemeColor, text: ThemeColor) {
        // The app theme's selection pair, text that reads on it included: the JSON's for Frost and
        // Violet, mixed from the terminal theme under "Match terminal theme".
        (background: ThemeColor(Palette.current.selection) ?? .black, text: ThemeColor(Palette.current.selectionText) ?? ThemeColor(r: 255, g: 255, b: 255))
    }

    /// The window wears the app's colours, like the main window (see `chromeColors`).
    private var chrome: ChromeColors {
        let dark = scheme == .dark
        // nil = the built-in terminal theme, which is in the lists under a name of its own.
        let name = dark ? settings.darkTheme : settings.lightTheme
        return chromeColors(settings.appTheme, terminal: name.flatMap { name in (dark ? darkThemes : lightThemes).first { $0.name == name } }, dark: dark)
    }

    var body: some View {
        let chrome = self.chrome
        Group {
            switch pane {
            case .terminal: scrolling { terminalPane(chrome) }
            case .aiTools: scrolling { aiToolsPane(chrome) }
            case .tools: scrolling { ToolsPaneView(pane: tools, chrome: chrome) }
            case .about: scrolling { AboutPane(chrome: chrome) }
            // Not in a scroll view: `swatchCenter` measures the picker from the window's bottom.
            default: appearancePane(chrome).padding(Self.padding)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The app's accent on the Mac's own controls (segments, stepper), in place of the Mac's accent colour.
        .tint(Color(nsColor: chrome.accent))
        // The colour runs up behind the title bar and the tabs; the controls stay below them.
        .background { Color(nsColor: chrome.window).ignoresSafeArea() }
    }

    /// A pane that scrolls as a whole when its rows outgrow the window's height for it. Its top
    /// margin is outside the scroll view: one that touches the title bar runs under it and the tabs.
    private func scrolling(@ViewBuilder _ pane: () -> some View) -> some View {
        ScrollView { pane().padding([.horizontal, .bottom], Self.padding) }
            .padding(.top, Self.padding)
    }

    private func appearancePane(_ chrome: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(chrome: chrome) {
                SettingsRow("Appearance", chrome: chrome) {
                    Picker("Appearance", selection: binding(\.appearance)) {
                        ForEach(AppSettings.Appearance.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                SettingsRow("App theme", note: "Colours the window, sidebar and tabs, and the built-in terminal theme. Match terminal theme takes the app's colours from the terminal theme you picked.", chrome: chrome) {
                    Picker("App theme", selection: binding(\.appTheme)) {
                        ForEach(AppSettings.ThemeChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    // A menu writes its title in the tint; the accent is for what is switched on.
                    .tint(Color(nsColor: chrome.text))
                }
                SettingsRow("Inspector", note: "Over the terminals slides in from the window's edge and closes on a click in the terminals, or on Esc while you type in it. Beside makes room for it.", chrome: chrome) {
                    Picker("Inspector", selection: binding(\.inspectorPlacement)) {
                        Text("Over the terminals").tag(AppSettings.InspectorPlacement.over)
                        Text("Beside").tag(AppSettings.InspectorPlacement.beside)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }
            // Room left over goes here: the picker keeps its place at the bottom (`swatchCenter`).
            Spacer(minLength: Self.sectionGap)
            themePicker(chrome)
        }
    }

    private func terminalPane(_ chrome: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: Self.sectionGap) {
            SettingsSection("Font", chrome: chrome) {
                // Default writes no font-family line, so the terminal's own font applies.
                SettingsRow("Family", note: "Default is the terminal's built-in font.", chrome: chrome) {
                    Picker("Font family", selection: binding(\.fontFamily)) {
                        Text("Default").tag(String?.none)
                        Divider()
                        ForEach(fontChoices, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                    // At most this wide: a very long family name is cut short, not the row.
                    .labelsHidden().frame(maxWidth: Self.fontMenuMaxWidth).fixedSize()
                    // A menu writes its title in the tint; the accent is for what is switched on.
                    .tint(Color(nsColor: chrome.text))
                }
                SettingsRow("Size", chrome: chrome) {
                    Stepper(value: binding(\.fontSize), in: AppSettings.fontSizes, step: 1) {
                        Text("\(settings.fontSize.formatted()) pt").monospacedDigit().foregroundStyle(Color(nsColor: chrome.text))
                    }
                    .accessibilityLabel("Font size")
                    .accessibilityValue("\(settings.fontSize.formatted()) points")
                }
                SettingsRow("Ligatures", note: "Draws pairs such as -> and != as one symbol, in fonts that have them.", chrome: chrome) {
                    Toggle("Ligatures", isOn: binding(\.ligatures)).toggleStyle(SettingsSwitch(chrome: chrome))
                }
            }
            SettingsSection("Cursor", footer: "New tabs use this cursor everywhere. At the prompt, a tab that is already open keeps its cursor's shape and blink until it is reopened.", chrome: chrome) {
                SettingsRow("Shape", chrome: chrome) {
                    Picker("Cursor style", selection: binding(\.cursorStyle)) {
                        ForEach(AppSettings.CursorStyle.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                SettingsRow("Blink", chrome: chrome) {
                    Toggle("Blink", isOn: binding(\.cursorBlink)).toggleStyle(SettingsSwitch(chrome: chrome))
                }
            }
            SettingsSection("Selection", footer: "Theme keeps the terminal theme's own colours for selected text.", chrome: chrome) {
                SettingsRow("Background", chrome: chrome) { colorChoice("Background", \.selectionBackground, start: Self.selectionStart.background) }
                SettingsRow("Text", chrome: chrome) { colorChoice("Text", \.selectionForeground, start: Self.selectionStart.text) }
            }
            SettingsSection("Keyboard", footer: "As Meta, Option+B reaches a program as Esc B. Shells, editors and coding agents use such keys. Choose “Types characters” to type é, € or π with Option.", chrome: chrome) {
                SettingsRow("Option key", chrome: chrome) {
                    Picker("Option key", selection: binding(\.optionAsMeta)) {
                        Text("Meta").tag(AppSettings.OptionAsMeta.both)
                        Text("Left Option is Meta").tag(AppSettings.OptionAsMeta.left)
                        Text("Types characters").tag(AppSettings.OptionAsMeta.off)
                    }
                    .labelsHidden().fixedSize()
                    .tint(Color(nsColor: chrome.text))
                }
            }
        }
    }

    /// One section per AI tool (a tool that gains a setting of its own gets a section here), plus
    /// Plan usage, the usage icons' look.
    private func aiToolsPane(_ chrome: ChromeColors) -> some View {
        VStack(alignment: .leading, spacing: Self.sectionGap) {
            SettingsSection("Claude Code", footer: "OpenTelemetry exports in your shell's rc file still apply to Claude Code and can send its metrics or logs elsewhere. "
                            + "Other programs that use OpenTelemetry and are started by hand in those terminals also send their metrics here (Termspace drops them).", chrome: chrome) {
                SettingsRow("Local usage telemetry", note: "New terminals tell Claude Code to send its token counters to Termspace on this Mac only (127.0.0.1). "
                            + "No prompts or replies are sent. Terminals already open are unchanged.", chrome: chrome) {
                    Toggle("Local usage telemetry", isOn: binding(\.claudeTelemetry)).toggleStyle(SettingsSwitch(chrome: chrome))
                }
            }
            SettingsSection("Plan usage", chrome: chrome) {
                SettingsRow("Usage icons", note: "The 5-hour, weekly and per-model limits of the tab in view, beside the title bar's buttons (and the plan's windows in the status bar).", chrome: chrome) {
                    HStack(spacing: 10) {
                        Picker("Usage icon style", selection: binding(\.usageStyle)) {
                            Text("Bar").tag(AppSettings.UsageStyle.bar)
                            Text("Ring").tag(AppSettings.UsageStyle.ring)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                        usageColorChoice(start: ThemeColor(chrome.accent) ?? ThemeColor(r: 0x5b, g: 0x8d, b: 0xef))
                    }
                }
            }
        }
    }

    /// A control's two-way link to one setting: reads the value it was given, reports an edit.
    private func binding<T>(_ key: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { settings[keyPath: key] }, set: { value in apply { $0[keyPath: key] = value } })
    }

    /// The chosen family stays in the menu even when the font has since been removed.
    private var fontChoices: [String] {
        guard let chosen = settings.fontFamily, !fonts.contains(chosen) else { return fonts }
        return [chosen] + fonts
    }

    /// By level (green, orange, red as each limit fills) or one colour, and its well.
    private func usageColorChoice(start: ThemeColor) -> some View {
        let own = settings.usageColor.flatMap { ThemeColor(hex: $0) }
        return HStack(spacing: 10) {
            Picker("Usage icon colour", selection: Binding(
                get: { own != nil },
                set: { one in
                    if !one, NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
                    apply { $0.usageColor = one ? start.hex : nil }
                }
            )) {
                Text("By level").tag(false)
                Text("One colour").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if let own {
                ColorPicker("Usage icon colour", selection: Binding(
                    get: { Color(nsColor: own.nsColor) },
                    set: { picked in if let color = ThemeColor(NSColor(picked)) { apply { $0.usageColor = color.hex } } }
                ), supportsOpacity: false)
                .labelsHidden()
            }
        }
    }

    /// Theme or Custom for one selection colour, and the colour well beside Custom. On Theme the
    /// setting is empty and there is no well to change.
    private func colorChoice(_ title: String, _ key: WritableKeyPath<AppSettings, String?>, start: ThemeColor) -> some View {
        let own = settings[keyPath: key].flatMap { ThemeColor(hex: $0) }
        return HStack(spacing: 10) {
            if let own {
                ColorPicker(title, selection: Binding(
                    get: { Color(nsColor: own.nsColor) },
                    set: { picked in if let color = ThemeColor(NSColor(picked)) { apply { $0[keyPath: key] = color.hex } } }
                ), supportsOpacity: false)
                .labelsHidden()
                .accessibilityLabel("Selection \(title.lowercased())")
            }
            Picker("Selection \(title.lowercased()) colour", selection: Binding(
                get: { own != nil },
                set: { custom in
                    // An open colour panel would go on editing the well that just went away.
                    if !custom, NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
                    apply { $0[keyPath: key] = custom ? start.hex : nil }
                }
            )) {
                Text("Theme").tag(false)
                Text("Custom").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    /// The terminal theme picker: Dark or Light, a search, and a scrolling grid of swatches, built
    /// as they scroll into view. A click on a swatch picks that theme for its side at once.
    private func themePicker(_ chrome: ChromeColors) -> some View {
        let light = lightSide ?? (scheme == .light)
        let themes = light ? lightThemes : darkThemes, key: WritableKeyPath<AppSettings, String?> = light ? \.lightTheme : \.darkTheme
        let builtin = light ? ThemePreview.builtinLightName : ThemePreview.builtinDarkName
        // A name that is no longer among the themes shows as the built-in one, which is what
        // the terminal falls back to.
        let selected = themes.first { $0.name == settings[keyPath: key] }?.name ?? builtin
        let shown = search.isEmpty ? themes : themes.filter { $0.name.localizedCaseInsensitiveContains(search) }
        return SettingsSection("Terminal theme", chrome: chrome) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Picker("Terminal theme for", selection: Binding(get: { light }, set: { showSide($0) })) {
                        Text("Dark").tag(false)
                        Text("Light").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer(minLength: 12)
                    SettingsSearchField(prompt: "Search themes", text: $search, chrome: chrome)
                }
                Text("Terminals wear the dark theme while the app is dark, and the light theme while it is light.")
                    .font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8).padding(.bottom, 8)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: Self.columns, spacing: Self.cellSpacing) {
                            ForEach(shown) { theme in
                                swatch(theme, selected: theme.name == selected, chrome) {
                                    apply { $0[keyPath: key] = theme.name == builtin ? nil : theme.name }
                                }
                            }
                        }
                        .padding(Self.gridInset)
                    }
                    // Opens on the theme in use, also when it sits far down the list. Runs again
                    // when the list arrives (the first time the window is shown) and when the
                    // picker changes sides.
                    .task(id: themes.count * 2 + (light ? 1 : 0)) { proxy.scrollTo(selected, anchor: .center) }
                }
                // Shorter only when the screen made the window shorter than the pane.
                .frame(maxHeight: Self.gridHeight)
                .overlay {
                    if shown.isEmpty, !search.isEmpty {
                        Text("No theme matches").font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted))
                    }
                }
                // A named group that keeps every swatch as its own element inside it.
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(light ? "Light" : "Dark") terminal theme")
            }
            .padding(Self.cardInset)
        }
    }

    /// Words a terminal might show, each in one of the theme's ANSI colours.
    private static let sampleWords = [("log", 4), ("diff", 5), ("+add", 2), ("-del", 1), ("warn", 3)]

    /// A small terminal in the theme's own colours, with its name below.
    private func swatch(_ theme: ThemePreview, selected: Bool, _ chrome: ChromeColors, pick: @escaping () -> Void) -> some View {
        func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
            // Only a family that is installed: SwiftUI logs a fault for every text in a missing one.
            if let family = settings.fontFamily, fonts.contains(family) { return .custom(family, size: size).weight(weight) }
            return .system(size: size, weight: weight, design: .monospaced)
        }
        return Button(action: pick) {
            VStack(alignment: .leading, spacing: Self.nameGap) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Aa").font(mono(15, .semibold)).foregroundStyle(Color(nsColor: theme.foreground.nsColor))
                    HStack(spacing: 5) {
                        ForEach(Self.sampleWords, id: \.0) { word, color in
                            Text(word).foregroundStyle(Color(nsColor: theme.palette[color].nsColor))
                        }
                    }
                    .font(mono(9))
                    .lineLimit(1)
                    .fixedSize()
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Self.swatchHeight)
                .background(Color(nsColor: theme.background.nsColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: selected ? chrome.accent : chrome.hairline), lineWidth: selected ? 2 : 1))
                Text(theme.name)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: selected ? chrome.text : chrome.muted))
                    .lineLimit(1)
                    .frame(height: Self.nameHeight)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(theme.name)
        .accessibilityLabel("\(theme.name) theme")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Settings → About (also Termspace › About Termspace): the app, its version and build, author and
/// copyright, all from its Info.plist, so they always match the build that runs.
struct AboutPane: View {
    let chrome: ChromeColors
    static let author = "Amarsanaa Jargal"
    static let site = URL(string: "https://amaraa87.github.io/termspace/")!
    /// The licence texts the app carries, both copied in by project.yml: Termspace's own (LICENSE) and
    /// those of everything it is built from (ThirdParty/licenses). Empty when the bundle lacks them.
    static var licences: [URL] {
        [Bundle.main.url(forResource: "LICENSE", withExtension: nil), Bundle.main.url(forResource: "licenses", withExtension: nil)].compactMap { $0 }
    }
    /// The FreeType line is the credit its licence (the FTL) asks for; the year is that of the FreeType in this build (2.13.2).
    static let notice = "Termspace is MIT-licensed. Terminals are drawn by Ghostty (MIT licence). "
        + "Portions of this software are copyright © 2023 The FreeType Project (www.freetype.org). All rights reserved."

    /// Version, build and copyright as the bundle has them ("?" for a key that is missing).
    static func facts(_ bundle: Bundle = .main) -> (version: String, build: String, copyright: String) {
        func key(_ name: String) -> String { bundle.object(forInfoDictionaryKey: name) as? String ?? "?" }
        return (key("CFBundleShortVersionString"), key("CFBundleVersion"), key("NSHumanReadableCopyright"))
    }

    var body: some View {
        let facts = Self.facts(), text = Color(nsColor: chrome.text), muted = Color(nsColor: chrome.muted)
        VStack(spacing: SettingsView.sectionGap) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88).accessibilityHidden(true)
                Text("Termspace").font(.system(size: 22, weight: .semibold)).foregroundStyle(text)
                Text("A native macOS workspace for AI coding agents, shells and SSH.").font(.system(size: 12)).foregroundStyle(muted)
            }
            SettingsSection(footer: Self.notice, chrome: chrome) {
                SettingsRow("Version", chrome: chrome) { Text(facts.version).foregroundStyle(text).textSelection(.enabled) }
                SettingsRow("Build", chrome: chrome) { Text(facts.build).foregroundStyle(text).textSelection(.enabled) }
                SettingsRow("Author", chrome: chrome) { Text(Self.author).foregroundStyle(text) }
                SettingsRow("Copyright", chrome: chrome) { Text(facts.copyright).foregroundStyle(text) }
                SettingsRow("Website", chrome: chrome) { Link("amaraa87.github.io/termspace", destination: Self.site) }
                SettingsRow("Licences", chrome: chrome) {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(Self.licences) }
                        .disabled(Self.licences.isEmpty)
                }
            }
        }
    }
}

/// A titled group of settings on a card, like a grouped form in System Settings, in the app's
/// colours (the inspector's cards wear the same). Rows are split by hairlines; `footer` is a muted
/// explanation under the card.
struct SettingsSection<Content: View>: View {
    var title: String?
    var footer: String?
    let chrome: ChromeColors
    @ViewBuilder var content: Content

    init(_ title: String? = nil, footer: String? = nil, chrome: ChromeColors, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.chrome = chrome
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(nsColor: chrome.text))
                    .padding(.leading, 2).accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Rectangle().fill(Color(nsColor: chrome.hairline)).frame(height: 1).padding(.leading, SettingsView.rowInset)
                        }
                        row
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: chrome.strip), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: chrome.hairline)))
            if let footer {
                Text(footer).font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted))
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2)
            }
        }
    }
}

/// One setting on a card: its name, what it does in a muted line under it, and its control at
/// the trailing edge.
struct SettingsRow<Control: View>: View {
    let title: String
    var note: String?
    let chrome: ChromeColors
    @ViewBuilder var control: Control

    init(_ title: String, note: String? = nil, chrome: ChromeColors, @ViewBuilder control: () -> Control) {
        self.title = title
        self.note = note
        self.chrome = chrome
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(Color(nsColor: chrome.text))
                if let note {
                    Text(note).font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted)).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control
        }
        .padding(.horizontal, SettingsView.rowInset).padding(.vertical, 8)
        .frame(minHeight: SettingsView.rowHeight)
    }
}

/// A switch in the app's colours: an accent track when on. The Mac's own switch turns grey in a
/// window that is not key, where on and off then differ only by where the knob is.
struct SettingsSwitch: ToggleStyle {
    let chrome: ChromeColors

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return Button { configuration.isOn.toggle() } label: {
            // A fill only: a stroked capsule picks up square ends in a window picture.
            Capsule().fill(Color(nsColor: on ? chrome.accent : chrome.hairline))
                .frame(width: 36, height: 20)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle().fill(.white).padding(2).shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.15), value: on)
        // Read out as the switch it is, under the toggle's own name.
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// A search field in the app's colours, like the search pill in the main window's title bar.
struct SettingsSearchField: View {
    let prompt: String
    @Binding var text: String
    let chrome: ChromeColors

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Color(nsColor: chrome.muted))
                .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(Color(nsColor: chrome.muted)))
                .textFieldStyle(.plain)
                .foregroundStyle(Color(nsColor: chrome.text))
                .accessibilityLabel(prompt)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(nsColor: chrome.muted))
                    .accessibilityLabel("Clear the search")
            }
        }
        .padding(.horizontal, 8)
        .frame(width: 210, height: 26)
        .background(Color(nsColor: chrome.elevated), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: chrome.hairline)))
    }
}

/// The tabs along the top of the Settings window, a symbol over each pane's name, in the app's
/// colours (a toolbar's own tabs were drawn on grey platters on macOS 27, whatever the app's
/// colours). They sit in the title bar, so they stay put while the panes change under them.
struct SettingsTabs: View {
    var pane = SettingsPane.appearance
    var settings = AppSettings()
    /// The terminal themes in use, for the colours under "Match terminal theme". nil = the built-in one.
    var darkTheme: ThemePreview?
    var lightTheme: ThemePreview?
    var choose: (SettingsPane) -> Void = { _ in }

    @Environment(\.colorScheme) private var scheme

    static let height: CGFloat = 60
    static let tabSize = CGSize(width: 82, height: 50)
    static let spacing: CGFloat = 4

    /// Where the middle of `pane`'s tab is across a row `width` wide (for the self-test). The
    /// tabs are centred, top to bottom too.
    static func center(of pane: SettingsPane, width: CGFloat) -> CGFloat {
        let count = CGFloat(SettingsPane.allCases.count), index = CGFloat(SettingsPane.allCases.firstIndex(of: pane) ?? 0)
        return (width - count * tabSize.width - (count - 1) * spacing) / 2 + index * (tabSize.width + spacing) + tabSize.width / 2
    }

    var body: some View {
        let dark = scheme == .dark
        let chrome = chromeColors(settings.appTheme, terminal: dark ? darkTheme : lightTheme, dark: dark)
        HStack(spacing: Self.spacing) {
            ForEach(SettingsPane.allCases, id: \.self) { tab in
                let on = tab == pane
                Button { choose(tab) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.symbol).font(.system(size: 17)).frame(height: 22)
                            .foregroundStyle(Color(nsColor: on ? chrome.accent : chrome.secondary))
                        Text(tab.title).font(.system(size: 11, weight: on ? .semibold : .regular))
                            .foregroundStyle(Color(nsColor: on ? chrome.text : chrome.secondary))
                    }
                    .frame(width: Self.tabSize.width, height: Self.tabSize.height)
                    // The selected tab is marked like the inspector's: the active surface, an accent edge.
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: chrome.activeSurface))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: chrome.accent)))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: chrome.hairline)).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings panes")
    }
}

/// Hosts the Appearance, Terminal and AI Tools panes. A click in it works on the first try even
/// when the window is not key.
final class SettingsHost: NSHostingView<SettingsView> {
    required init(rootView: SettingsView) {
        super.init(rootView: rootView)
        sizingOptions = [] // the window takes each pane's height itself (`SettingsWindowController.fit`)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Hosts the tabs in the title bar, at a fixed height. A click works on the first try even when
/// the window is not key.
final class SettingsTabsHost: NSHostingView<SettingsTabs> {
    required init(rootView: SettingsTabs) {
        super.init(rootView: rootView)
        sizingOptions = []
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Owns the Settings window. It holds a copy of the settings; every edit goes out through
/// `onChange`, and the app saves it and applies it to the running terminals.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    /// Setting this redraws the window. It does not call `onChange`.
    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            // nil for "System": the window, and the colours the view derives, then follow the Mac.
            if settings.appearance != oldValue.appearance { window.appearance = settings.appearance.nsAppearance }
            refresh()
        }
    }
    /// Called with the new settings after every edit made in the window (or through `apply`).
    var onChange: (AppSettings) -> Void = { _ in }
    /// The window closed. The search field may have had the keyboard, so the app gives it back
    /// to the terminal here.
    var onClose: () -> Void = {}
    let window: NSWindow
    let host = SettingsHost(rootView: SettingsView())
    /// The tabs in the title bar, one per pane.
    let tabs = SettingsTabsHost(rootView: SettingsTabs())
    /// The Shortcuts pane (SettingsShortcuts.swift).
    let shortcuts = ShortcutsSection()
    /// The pane on show. A window opened again shows the pane it had.
    private(set) var pane = SettingsPane.appearance
    /// The Claude Code config folders; the Tools pane lists `~/.claude`'s tools (none in a test run).
    var claudeFolders: [URL] = []
    /// The Tools pane's list, read once per showing of the pane: a plugin may have come or gone.
    private var toolList: [ClaudeTool]?
    /// The side the theme picker was switched to; nil = the side the window wears. Forgotten when
    /// the window closes, so it opens on the theme in use.
    private var pickerSide: Bool?

    private let themesDirectory: URL
    /// The pickers' contents, without the built-in theme (that one changes with the app theme).
    /// Read on the first `show()`: about 800 theme files and the font list take roughly a tenth
    /// of a second, which is not launch work.
    // ponytail: read once per launch, so a font installed while the app runs is listed after a
    // restart. Listen for NSFontManager's font-set change if that ever matters.
    private var lists: (dark: [ThemePreview], light: [ThemePreview], fonts: [String])?

    init(settings: AppSettings, themesDirectory: URL) {
        self.settings = settings
        self.themesDirectory = themesDirectory
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsView.width, height: SettingsPane.appearance.height),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        super.init()
        // A Mac app's Settings window is named after the pane it shows.
        window.title = pane.title
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.delegate = self
        window.appearance = settings.appearance.nsAppearance
        // The tabs go under the title, across the window, where a toolbar would be.
        tabs.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: SettingsTabs.height)
        let bar = NSTitlebarAccessoryViewController()
        // Before the view is set, or the row gets the system's 36 points and not its own height.
        bar.automaticallyAdjustsSize = false
        bar.view = tabs
        bar.layoutAttribute = .bottom
        window.addTitlebarAccessoryViewController(bar)
        // A display unplugged, rearranged or set to larger text: the window can't be resized by
        // hand, so it fits itself again, as it does when it moves to another screen.
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidChangeScreen(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        fit()
        window.center()
        shortcuts.install(in: window, themesDirectory: themesDirectory) { [weak self] edit in self?.apply(edit) }
        refresh()
    }

    /// Opens the window, or brings it forward. Never activates the app: the caller decides that.
    func show() {
        toolList = nil
        if lists == nil {
            let all = TerminalThemes.all(in: themesDirectory)
            lists = (dark: all.filter(\.isDark), light: all.filter { !$0.isDark }, fonts: Self.fixedPitchFamilies())
            refresh()
        } else if pane == .tools {
            refresh() // the list read again: Claude Code or a plugin may have come since it was last open
        }
        window.makeKeyAndOrderFront(nil)
        fit() // on the screen it is on now, which may be smaller than the pane
    }

    /// Exactly what a control in the window does: change the settings, redraw, tell the app.
    func apply(_ edit: (inout AppSettings) -> Void) {
        var edited = settings
        edit(&edited)
        guard edited != settings else { return }
        settings = edited
        onChange(edited)
    }

    /// Shows `pane`: its tab is marked and the window takes its height.
    func select(_ pane: SettingsPane) {
        guard pane != self.pane else { return }
        // The colour panel belongs to the Terminal pane's wells; it goes with them.
        if NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
        self.pane = pane
        if pane == .tools { toolList = nil }
        window.title = pane.title
        shortcuts.showsShortcuts = pane == .shortcuts
        refresh()
        fit()
    }

    /// The window takes the pane's height under the title bar and the tabs (see `fitted`).
    /// Animated while the window is on screen, unless Reduce Motion is on.
    private func fit() {
        let bars = window.frame.height - window.contentLayoutRect.height
        // No screen of its own before the window is first shown: the main one, where it is centred.
        let frame = Self.fitted(window.frame, height: bars + pane.height, on: (window.screen ?? NSScreen.main)?.visibleFrame)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true, animate: window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// `frame` made `height` tall with its top edge where it was, but no taller than `screen` (a
    /// screen's visible frame), and moved up when its bottom would be off it. The window can't be
    /// resized by hand, so a pane taller than a small screen would otherwise be out of reach.
    static func fitted(_ frame: NSRect, height: CGFloat, on screen: NSRect?) -> NSRect {
        var frame = frame
        let height = min(height, screen?.height ?? height)
        frame.origin.y += frame.height - height
        frame.size.height = height
        if let screen { frame.origin.y = min(max(frame.origin.y, screen.minY), screen.maxY - height) }
        return frame
    }

    private func refresh() {
        var view = SettingsView()
        view.settings = settings
        // The built-in theme first, in the colours the app theme gives it right now.
        view.darkThemes = lists.map { [.builtin(dark: true, for: settings.builtinTheme)] + $0.dark } ?? []
        view.lightThemes = lists.map { [.builtin(dark: false, for: settings.builtinTheme)] + $0.light } ?? []
        view.fonts = lists?.fonts ?? []
        view.pane = pane
        view.lightSide = pickerSide
        view.showSide = { [weak self] light in
            self?.pickerSide = light
            self?.refresh()
        }
        view.apply = { [weak self] edit in self?.apply(edit) }
        if pane == .tools {
            if toolList == nil {
                let config = claudeFolders.first { $0.lastPathComponent == ".claude" } ?? claudeFolders.first
                toolList = config.map { ClaudeTools.all(configFolder: $0) } ?? ClaudeTools.builtIn
            }
            view.tools = ToolsPane(tools: toolList ?? [], pinned: settings.pinnedCommands,
                                   setPinned: { [weak self] pins in self?.apply { $0.pinnedTools = pins } })
        }
        host.rootView = view
        var bar = SettingsTabs()
        bar.pane = pane
        bar.settings = settings
        bar.darkTheme = settings.darkTheme.flatMap { TerminalThemes.preview($0, in: themesDirectory) }
        bar.lightTheme = settings.lightTheme.flatMap { TerminalThemes.preview($0, in: themesDirectory) }
        bar.choose = { [weak self] pane in self?.select(pane) }
        tabs.rootView = bar
        shortcuts.show(settings)
    }

    /// Moved to another screen, maybe a shorter one: the pane fits that one (see `fitted`).
    func windowDidChangeScreen(_ notification: Notification) { fit() }

    func windowWillClose(_ notification: Notification) {
        // The colour panel belongs to this window's wells; it should not outlive them.
        if NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
        pickerSide = nil
        refresh()
        onClose()
    }

    /// Families with at least one fixed-width face, straight from the font manager's own flags.
    private static func fixedPitchFamilies() -> [String] {
        let manager = NSFontManager.shared
        return manager.availableFontFamilies.filter { family in
            // Each member is [name, style, weight, traits].
            manager.availableMembers(ofFontFamily: family)?.contains { member in
                member.count > 3 && NSFontTraitMask(rawValue: (member[3] as? UInt) ?? 0).contains(.fixedPitchFontMask)
            } ?? false
        }
    }
}
