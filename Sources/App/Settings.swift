import AppKit

/// What the user chose in Settings. Kept as `settings.json` beside the saved layout.
/// The defaults are the Frost look and the terminal behaviour the app had before there were settings.
struct AppSettings: Codable, Equatable {
    enum Appearance: String, Codable, CaseIterable { case system, light, dark }
    enum CursorStyle: String, Codable, CaseIterable { case bar, block, underline }
    /// The look of the app itself: one of the app themes, or colours worked out from the
    /// terminal theme in use.
    enum ThemeChoice: String, Codable, CaseIterable {
        case frost, violet, terminal
        /// The app theme behind this choice. nil = follow the terminal theme.
        var table: AppTheme? { AppTheme(rawValue: rawValue) }
        var title: String { table?.title ?? "Match terminal theme" }
    }

    /// Which Option keys work as Meta in the terminal.
    enum OptionAsMeta: String, Codable, CaseIterable { case both, left, off }
    /// Where the inspector goes: beside the terminals, which make room for it, or over them,
    /// sliding in from its edge and away again.
    enum InspectorPlacement: String, Codable, CaseIterable { case beside, over }
    /// The usage icons in the title bar and the footer: a bar like the Mac's battery, or a ring.
    enum UsageStyle: String, Codable, CaseIterable { case bar, ring }

    var appearance = Appearance.dark
    var appTheme = ThemeChoice.frost
    /// A bundled theme's name for each colour scheme. nil = the built-in Termspace theme.
    var darkTheme: String?
    var lightTheme: String?
    /// nil = the font Ghostty ships with.
    var fontFamily: String?
    var fontSize: Double = 13
    var ligatures = true
    var cursorStyle = CursorStyle.bar
    var cursorBlink = true
    /// "#rrggbb". nil = the theme's own selection colours.
    var selectionBackground: String?
    var selectionForeground: String?
    /// The shortcuts the user changed: a command's id to its shortcut as text ("cmd+y"), "" for
    /// none. Commands that are not in here have their default (see Shortcuts.swift).
    var shortcuts: [String: String] = [:]
    /// With Meta, Option+B reaches a program as Esc B, which shells, editors and agents use (back
    /// one word, and so on). Without it Option types its own characters (é, €, π).
    var optionAsMeta = OptionAsMeta.both
    /// The default shortcuts `shortcuts` was written against: 1 = before ⌘K went to Clear and
    /// the palette to ⌘/ (2026-11-12), 2 = before Open File Beside got ⇧⌘O, 3 = before New Window
    /// got ⇧⌘N, 4 = before New Workspace with Layout got ⌥⌘N (2026-11-16). An older file is read as
    /// moved over (see `Shortcuts.migrated`).
    var shortcutDefaults = 5
    /// New terminals tell Claude Code to send its token counters to this app, on this Mac (unless
    /// an rc file's OpenTelemetry exports send them elsewhere; Telemetry.swift). Off unless switched on.
    var claudeTelemetry = false
    var inspectorPlacement = InspectorPlacement.over
    var usageStyle = UsageStyle.bar
    /// One colour for the usage icons ("#rrggbb"); nil colours each by how full it is.
    var usageColor: String?
    /// The tools pinned to the sidebar, as the commands they type ("/ship"); nil = `ClaudeTools.defaultPins`.
    var pinnedTools: [String]?
    /// The pins as the sidebar shows them: only commands a pin may type (`ClaudeTools.allowsCommand`),
    /// each once (a hand-edited file may repeat one).
    var pinnedCommands: [String] {
        var seen = Set<String>()
        return (pinnedTools ?? ClaudeTools.defaultPins).filter { ClaudeTools.allowsCommand($0) && seen.insert($0).inserted }
    }

    static let fontSizes: ClosedRange<Double> = 9...24

    init() {}

    /// Written by hand so an older or hand-edited file still loads: a missing key keeps its
    /// default, an unknown key is skipped, and one bad value does not throw away the rest.
    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        func value<T: Decodable>(_ key: CodingKeys) -> T? { try? c.decodeIfPresent(T.self, forKey: key) }
        appearance = value(.appearance) ?? appearance
        appTheme = value(.appTheme) ?? appTheme
        darkTheme = value(.darkTheme)
        lightTheme = value(.lightTheme)
        fontFamily = value(.fontFamily)
        fontSize = min(max(value(.fontSize) ?? fontSize, Self.fontSizes.lowerBound), Self.fontSizes.upperBound)
        ligatures = value(.ligatures) ?? ligatures
        cursorStyle = value(.cursorStyle) ?? cursorStyle
        cursorBlink = value(.cursorBlink) ?? cursorBlink
        selectionBackground = value(.selectionBackground)
        selectionForeground = value(.selectionForeground)
        // One entry of the wrong kind (a number, null) is skipped; the others are kept. Dropping
        // them all would lose them for good at the next save.
        struct Entry: Decodable {
            let text: String?
            init(from decoder: Decoder) throws { text = try? decoder.singleValueContainer().decode(String.self) }
        }
        if let entries: [String: Entry] = value(.shortcuts) { shortcuts = entries.compactMapValues(\.text) }
        let written: Int = value(.shortcutDefaults) ?? 1
        if written < 5 { shortcuts = Shortcuts.migrated(shortcuts, from: written) }
        optionAsMeta = value(.optionAsMeta) ?? optionAsMeta
        claudeTelemetry = value(.claudeTelemetry) ?? claudeTelemetry
        inspectorPlacement = value(.inspectorPlacement) ?? inspectorPlacement
        usageStyle = value(.usageStyle) ?? usageStyle
        usageColor = (value(.usageColor) as String?).flatMap { ThemeColor(hex: $0)?.hex }
        if let entries: [Entry] = value(.pinnedTools) { pinnedTools = entries.compactMap(\.text) }
    }

    /// A missing or unreadable file gives the defaults.
    static func load(from url: URL) -> AppSettings {
        // Only a missing file means "no settings yet". One that is there but can't be read (a
        // typo from editing it by hand) is moved aside, or the next change would save over it.
        guard FileManager.default.fileExists(atPath: url.path) else { return AppSettings() }
        // An older file's shortcuts are moved over on every read until the app next saves; the
        // same file always gives the same result, and the file itself is never rewritten here.
        if let data = boundedFile(at: url.path, limit: largestOwnFile), let settings = try? JSONDecoder().decode(AppSettings.self, from: data) { return settings }
        let aside = url.appendingPathExtension("unreadable")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        NSLog("[Termspace] could not read the settings; kept the file as %@ and started with the defaults", aside.path)
        return AppSettings()
    }

    /// Queues the write on `fileWrites` and returns; `fileWrites.sync {}` waits for it.
    func save(to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return NSLog("[Termspace] could not encode the settings") }
        fileWrites.async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try writeWhole(data, to: url) // a torn file would be moved aside and every setting lost
            } catch {
                NSLog("[Termspace] could not save the settings: %@", "\(error)")
            }
        }
    }
}

extension AppSettings.Appearance {
    /// What to set on a window. nil lets the window follow the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

extension AppSettings {
    /// Whether the terminals should show their dark theme right now.
    @MainActor var isDark: Bool {
        (appearance.nsAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

// MARK: Colours and themes

/// One opaque colour, 8 bits a channel: what a theme file and `settings.json` can hold.
struct ThemeColor: Hashable, Sendable {
    var r, g, b: UInt8

    static let black = ThemeColor(r: 0, g: 0, b: 0)

    init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }

    /// As 0xRRGGBB, the form the app themes are written in.
    var rgb: UInt32 { UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b) }

    /// "#rrggbb" or "rrggbb", nothing else. Every colour that reaches the generated config
    /// passes through here, so stray text in `settings.json` can't become a config line.
    init?(hex: some StringProtocol) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : hex[...]
        guard digits.utf8.count == 6, digits.allSatisfy(\.isHexDigit), let v = UInt32(digits, radix: 16) else { return nil }
        self.init(r: UInt8(v >> 16), g: UInt8(v >> 8 & 0xff), b: UInt8(v & 0xff))
    }

    /// From a colour well. nil for a colour that has no RGB form (a pattern).
    init?(_ color: NSColor) {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ x: CGFloat) -> UInt8 { UInt8((min(max(x, 0), 1) * 255).rounded()) }
        self.init(r: byte(c.redComponent), g: byte(c.greenComponent), b: byte(c.blueComponent))
    }

    var hex: String { String(format: "#%02x%02x%02x", r, g, b) }
    var nsColor: NSColor { NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
    /// Perceived brightness below the middle (the usual 30/59/11 weighting of red, green, blue).
    var isDark: Bool { 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b) < 127.5 }

    /// This colour moved `amount` (0...1) of the way to `other`.
    func mixed(_ amount: Double, toward other: ThemeColor) -> ThemeColor {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Double(a) + (Double(b) - Double(a)) * amount).rounded()) }
        return ThemeColor(r: mix(r, other.r), g: mix(g, other.g), b: mix(b, other.b))
    }

    /// How far apart this colour and `other` are in brightness, as the web's accessibility rules
    /// (WCAG) measure it: 1 = the same, 21 = black on white. Small text wants 4.5 or more.
    func contrast(with other: ThemeColor) -> Double {
        func luminance(_ c: ThemeColor) -> Double {
            func linear(_ v: UInt8) -> Double {
                let x = Double(v) / 255
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
        }
        let a = luminance(self), b = luminance(other)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

/// The colours of one terminal theme: enough to draw a sample of it and to tint the app around it.
struct ThemePreview: Equatable, Identifiable, Sendable {
    var name: String
    var background: ThemeColor
    var foreground: ThemeColor
    /// The 16 ANSI colours.
    var palette: [ThemeColor]
    var isDark: Bool { background.isDark }
    var id: String { name }

    static let builtinDarkName = "Termspace Dark", builtinLightName = "Termspace Light"

    /// The built-in terminal theme that goes with an app theme.
    static func builtin(dark: Bool, for theme: AppTheme) -> ThemePreview {
        ThemePreview(name: dark ? builtinDarkName : builtinLightName,
                     text: AppSettings.builtinThemeFiles(for: theme)[dark ? AppSettings.darkThemeFile : AppSettings.lightThemeFile]!)!
    }

    /// Reads a Ghostty theme file (`key = value` lines). nil when it names no background or
    /// foreground we can read. ANSI colours the file leaves out are Ghostty's defaults.
    init?(name: String, text: String) {
        var colors: [Substring: ThemeColor] = [:]
        var palette = Self.ghosttyDefaultPalette
        // "key = value", split at the first "=" with the blanks around each half dropped.
        func halves(_ s: Substring) -> (Substring, Substring)? {
            guard let eq = s.firstIndex(of: "=") else { return nil }
            func trimmed(_ part: Substring) -> Substring {
                var part = part.drop(while: \.isWhitespace)
                while part.last?.isWhitespace == true { part.removeLast() }
                return part
            }
            return (trimmed(s[..<eq]), trimmed(s[s.index(after: eq)...]))
        }
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (key, value) = halves(line) else { continue }
            if key == "palette" {
                // "palette = 4=#81a2be"
                if let (index, color) = halves(value), let i = Int(index), palette.indices.contains(i), let c = ThemeColor(hex: color) { palette[i] = c }
            } else if let c = ThemeColor(hex: value) {
                colors[key] = c
            }
        }
        guard let background = colors["background"], let foreground = colors["foreground"] else { return nil }
        self.name = name
        self.background = background
        self.foreground = foreground
        self.palette = palette
    }

    /// Ghostty's own 16 ANSI colours (src/terminal/color.zig, `Name.default`).
    private static let ghosttyDefaultPalette = [
        "#1d1f21", "#cc6666", "#b5bd68", "#f0c674", "#81a2be", "#b294bb", "#8abeb7", "#c5c8c6",
        "#666666", "#d54e53", "#b9ca4a", "#e7c547", "#7aa6da", "#c397d8", "#70c0b1", "#eaeaea",
    ].map { ThemeColor(hex: $0)! }
}

/// The terminal themes that ship inside the app (Ghostty's theme files, one per name).
@MainActor
enum TerminalThemes {
    /// Parsed files by path. A file that did not parse is remembered too, so it is read once.
    private static var cache: [String: ThemePreview?] = [:]

    /// The file of the bundled theme `name`, or nil when there is no such theme. The name comes
    /// from `settings.json`, so only a plain file name inside the folder passes: no path, no
    /// control characters.
    nonisolated static func file(for name: String, in directory: URL) -> URL? {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let url = directory.appendingPathComponent(name)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue ? url : nil
    }

    static func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// One theme, read when first asked for and kept in memory after that.
    static func preview(_ name: String, in directory: URL) -> ThemePreview? {
        guard let url = file(for: name, in: directory) else { return nil }
        if let known = cache[url.path] { return known }
        let parsed = boundedText(at: url.path, limit: 256 * 1024).flatMap { ThemePreview(name: name, text: $0) }
        cache.updateValue(parsed, forKey: url.path)
        return parsed
    }

    /// Every bundled theme that parses, by name. Reads the whole folder the first time (about
    /// 800 small files), so call it when the theme picker opens, not at launch.
    static func all(in directory: URL) -> [ThemePreview] {
        names(in: directory).compactMap { preview($0, in: directory) }
    }
}

// MARK: The generated Ghostty config

extension AppSettings {
    static let darkThemeFile = "dark.theme", lightThemeFile = "light.theme"

    /// The app theme whose terminal colours the two built-in theme files carry. "Match terminal
    /// theme" has no table of its own, so there they are the default theme's.
    var builtinTheme: AppTheme { appTheme.table ?? .frost }

    /// The two built-in terminal themes of an app theme, as file name → Ghostty theme text. The
    /// app writes them into its own folder and the config points at them when no bundled theme
    /// is chosen, so a pane and its terminal are then one surface.
    static func builtinThemeFiles(for theme: AppTheme) -> [String: String] {
        // Both sides carry their 16 ANSI colours from the theme's table (Termspace-Colors.json).
        [darkThemeFile: theme.terminalTheme(dark: true), lightThemeFile: theme.terminalTheme(dark: false)]
    }

    /// The whole Ghostty config for these settings. `themesDirectory` holds the bundled themes,
    /// `builtinThemesDirectory` is where the app wrote `builtinThemeFiles()`, and `extra` is
    /// appended as it is (test runs switch vsync off there).
    /// Colours that differ between light and dark are never written here: Ghostty replays this
    /// file over whichever theme is active, so they would win in both.
    func ghosttyConfig(themesDirectory: URL, builtinThemesDirectory: URL, extra: String) -> String {
        // Always a full path in quotes. A bare name could be shadowed by a file in
        // ~/.config/ghostty/themes, and the quotes keep a comma in a folder name from ending
        // the value (Ghostty reads it like a Zig string, so \ and " are escaped).
        // A path with a control character in it (a line break above all) is never written: it
        // would end the line, and what follows would be read as settings of its own. A theme in
        // such a folder falls back to the built-in one; if that folder is such a one too, there
        // is no theme line and the terminal wears Ghostty's own colours.
        func quoted(_ url: URL) -> String? {
            let path = url.path
            guard !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }) else { return nil }
            return "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        func themePath(_ name: String?, builtin: String) -> String? {
            name.flatMap { TerminalThemes.file(for: $0, in: themesDirectory) }.flatMap(quoted) ?? quoted(builtinThemesDirectory.appendingPathComponent(builtin))
        }
        var lines: [String] = []
        if let light = themePath(lightTheme, builtin: Self.lightThemeFile), let dark = themePath(darkTheme, builtin: Self.darkThemeFile) {
            lines.append("theme = light:\(light),dark:\(dark)")
        }
        lines += [
            "font-size = \(String(format: "%g", min(max(fontSize, Self.fontSizes.lowerBound), Self.fontSizes.upperBound)))",
            "cursor-style = \(cursorStyle.rawValue)",
        ]
        // The name comes from a file the user can edit: a line break in it would start a new
        // config line, so control characters are dropped.
        let family = String(String.UnicodeScalarView((fontFamily ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        if !family.isEmpty { lines.append("font-family = \(family)") }
        // Ghostty's own recipe for "most ligatures off" (Config.zig, font-feature).
        if !ligatures { lines += ["font-feature = -calt", "font-feature = -liga", "font-feature = -dlig"] }
        // Blinking is Ghostty's default, and leaving the key out also lets a program stop the
        // blinking the old way (DEC mode 12). Writing "true" would take that away.
        if !cursorBlink { lines.append("cursor-style-blink = false") }
        // Shell integration draws a bar at the prompt whatever cursor-style says. That matches
        // the default; for any other shape the prompt has to follow the setting instead.
        // ponytail: a shell reads this, and whether its prompt bar blinks, when it starts. So
        // tabs already open keep their prompt cursor (shape and blink) until they are reopened;
        // only the cursor inside running programs changes live. Writing no-cursor always would
        // make both live everywhere, at the price of zsh vi-mode's block/bar switching.
        if cursorStyle != .bar { lines.append("shell-integration-features = no-cursor") }
        if let c = selectionBackground.flatMap({ ThemeColor(hex: $0) }) { lines.append("selection-background = \(c.hex)") }
        if let c = selectionForeground.flatMap({ ThemeColor(hex: $0) }) { lines.append("selection-foreground = \(c.hex)") }
        // Always written: left out, Ghostty decides by the keyboard layout's name, and only the
        // two US layouts get Meta.
        lines.append("macos-option-as-alt = \(optionAsMeta == .both ? "true" : optionAsMeta == .left ? "left" : "false")")
        // A Japanese keyboard types backslash as Option+¥. With both Option keys as Meta that
        // would be lost, so the key gives a backslash again. It is named by the character it
        // types, because Ghostty has no key name that matches this key on a Mac. That is also
        // why it is left out when an Option key still types characters: that key types the
        // backslash itself, and this line would turn its ¥ on a US keyboard (Option+Y) into one.
        if optionAsMeta == .both { lines.append(#"keybind = alt+¥=text:\x5c"#) }
        // The app's own shortcuts are menu items and never go into this file.
        return #"""
        # Generated by Termspace from its settings. Edits here are overwritten.
        keybind = clear
        # macOS "natural text editing" keys that `clear` removed (Ghostty defaults, Config.zig).
        keybind = super+arrow_right=text:\x05
        keybind = super+arrow_left=text:\x01
        keybind = super+backspace=text:\x15
        keybind = alt+arrow_left=esc:b
        keybind = alt+arrow_right=esc:f
        # Scrolling and prompt-to-prompt keys that `clear` removed (Ghostty defaults too).
        keybind = super+home=scroll_to_top
        keybind = super+end=scroll_to_bottom
        keybind = super+page_up=scroll_page_up
        keybind = super+page_down=scroll_page_down
        keybind = super+arrow_up=jump_to_prompt:-1
        keybind = super+arrow_down=jump_to_prompt:1
        working-directory = home
        window-padding-x = 14
        window-padding-y = 10
        window-padding-balance = true
        shell-integration = detect

        """# + lines.joined(separator: "\n") + "\n" + extra
    }
}

// MARK: App colours

/// The colours of the app's own surfaces: window, panes, tab strips, sidebar and title bar, each
/// a token of the theme's table (Termspace-Colors.json), never a mix of its own.
struct ChromeColors: Equatable {
    /// The window behind everything; a pane and its terminal sit on the same colour.
    var window, pane: NSColor
    /// A pane's header (surface), the focused pane's header (elevated), a pill, the search field or
    /// a toast (elevated), a chip (active surface).
    var header, headerFocused, activeTab, chip: NSColor
    /// The status bar, the command palette, Settings panels and inspector cards.
    var strip: NSColor
    /// The workspaces sidebar.
    var sidebar: NSColor
    /// The three raised steps by name, and selected rows and tabs (active surface).
    var surface, elevated, activeSurface: NSColor
    var hairline: NSColor
    /// Three levels of text: full, a step down (second lines, icons), muted (hints, tabs not in front).
    var text, secondary, muted: NSColor
    var accent: NSColor
    /// A terminal at work: the theme's second hue.
    var working: NSColor
    /// Text on an accent-coloured button.
    var onAccent: NSColor
    /// Done, needs attention, failed. Always beside a word or a symbol.
    var success, warning, danger: NSColor
    /// Selected text (in a file beside the terminals, Settings' colour wells).
    var selection, selectionText: NSColor

    init(_ c: AppTheme.Colors) {
        func color(_ rgb: UInt32) -> NSColor { AppTheme.color(rgb) }
        window = color(c.background)
        pane = color(c.terminal)
        strip = color(c.surface)
        sidebar = color(c.sidebar)
        surface = color(c.surface)
        elevated = color(c.elevated)
        activeSurface = color(c.activeSurface)
        header = surface
        headerFocused = elevated
        activeTab = elevated
        chip = activeSurface
        hairline = color(c.border)
        text = color(c.text)
        // The one level the table has no token for: halfway between muted and text.
        secondary = color(AppTheme.mix(c.muted, c.text, 0.5))
        muted = color(c.muted)
        accent = color(c.accent)
        working = color(c.secondary)
        onAccent = color(c.onAccent)
        success = color(c.success)
        warning = color(c.warning)
        danger = color(c.error)
        selection = color(c.selection)
        selectionText = color(c.selectionText)
    }

    /// A workspace's colour on these surfaces: the dark side's value when the window is dark.
    // ponytail: under "Match terminal theme" the dot sits on the terminal theme's own background and
    // nothing moves it, as nothing moves the status colours there today. Step the five toward white
    // or black in the loop's 5 % steps, as chromeColors does for faint text, if the owner uses such
    // a theme.
    func workspace(_ color: WorkspaceColor) -> NSColor { AppTheme.color(color.rgb(dark: ThemeColor(window)?.isDark ?? true)) }

    /// The text levels that read too faintly on a surface they are drawn on (empty = all good).
    /// Text wants 7:1 and the two softer levels 4.5:1. A chip only ever holds secondary text, so
    /// muted is not asked there; a selected row holds all three (a palette row's subtitle, a Git
    /// row's folder, a bell in the sidebar).
    func faintPairs() -> [(level: String, ground: String, ratio: Double)] {
        func rgb(_ color: NSColor) -> UInt32 { ThemeColor(color)?.rgb ?? 0 }
        let plain = [("window", rgb(window)), ("pane", rgb(pane)), ("header", rgb(header)), ("focused header", rgb(headerFocused)),
                     ("pill", rgb(activeTab)), ("sidebar", rgb(sidebar))]
        // A selected row (sidebar, palette, inspector) is the active surface with an accent border.
        let selectedRow = [("selected row", rgb(activeSurface))]
        var faint: [(level: String, ground: String, ratio: Double)] = []
        for (level, color, want, grounds) in [("text", text, 7.0, plain + selectedRow), ("muted", muted, 4.5, plain + selectedRow),
                                              ("secondary", secondary, 4.5, plain + selectedRow + [("chip", rgb(chip))])] {
            for (ground, surface) in grounds {
                let ratio = AppTheme.contrast(rgb(color), surface)
                if ratio < want { faint.append((level, ground, ratio)) }
            }
        }
        return faint
    }
}

/// The app's colours for a choice in Settings. Frost and Violet come from their own tables.
/// "Match terminal theme" works them out from the terminal theme in use (`terminal`), so the
/// sidebar, tabs and title bar sit in the same family as the terminal; with the built-in
/// terminal theme (`terminal` nil) there is nothing to match, and that theme is Frost's.
func chromeColors(_ choice: AppSettings.ThemeChoice, terminal: ThemePreview?, dark: Bool) -> ChromeColors {
    if let theme = choice.table { return ChromeColors(theme.colors(dark: dark)) }
    guard let terminal else { return ChromeColors(AppTheme.frost.colors(dark: dark)) }
    let bg = terminal.background.rgb, fg = terminal.foreground.rgb
    // A terminal theme names no accent: the hues, status colours and selection are Frost's (the
    // default family); the surfaces step away from the terminal's own background.
    let hues = AppTheme.frost.colors(dark: terminal.isDark)
    func mix(_ t: Double) -> UInt32 { AppTheme.mix(bg, fg, t) }
    // The window sits a step behind the panes: darker in both schemes, by less on a light one.
    var colors = AppTheme.Colors(background: AppTheme.mix(bg, 0x000000, terminal.isDark ? 0.14 : 0.05), sidebar: bg, surface: mix(0.035),
                                 // Active surface at 0.10 (not further): a mid-tone theme such as The Fog keeps 7:1 text on it.
                                 elevated: mix(0.07), border: mix(0.10), activeSurface: mix(0.10), text: fg, muted: mix(0.56),
                                 accent: hues.accent, accentHover: hues.accentHover, secondary: hues.secondary, onAccent: hues.onAccent,
                                 success: hues.success, warning: hues.warning, error: hues.error,
                                 selection: AppTheme.mix(bg, hues.accent, 0.35), selectionText: fg, cursor: hues.accent,
                                 terminal: bg, palette: hues.palette) // the palette is unused here: the bundled theme brings its own
    // Many themes have soft text to begin with. A text level that reads too faintly is moved,
    // a little at a time, away from the background until it stands out on every surface.
    // ponytail: a theme whose background is a middle grey can't reach 7:1 even with white or
    // black text; it gets the best those 40 steps give.
    let end: UInt32 = terminal.isDark ? 0xFFFFFF : 0x000000
    var chrome = ChromeColors(colors)
    for _ in 0..<40 {
        let faint = chrome.faintPairs()
        if faint.isEmpty { break }
        if faint.contains(where: { $0.level == "text" }) { colors.text = AppTheme.mix(colors.text, end, 0.05) }
        if faint.contains(where: { $0.level != "text" }) { colors.muted = AppTheme.mix(colors.muted, end, 0.05) }
        chrome = ChromeColors(colors)
    }
    return chrome
}

// MARK: Self-check

extension AppSettings {
    /// Checks of everything above that needs no window. Empty = all good; otherwise one line
    /// per thing that is wrong. `themesDirectory` = the bundled themes.
    @MainActor
    static func selfCheck(themesDirectory: URL) -> [String] {
        var failures: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
        func decode(_ json: String) -> AppSettings? { try? JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }

        // Decoding
        expect(decode("{}") == AppSettings(), "an empty file decodes to the defaults")
        let odd = decode(#"{"fontSize": 15, "someFutureKey": [1, 2], "appearance": "light", "cursorStyle": "wobbly", "ligatures": "yes"}"#)
        expect(odd?.fontSize == 15 && odd?.appearance == .light, "known keys are read beside unknown ones")
        expect(odd?.cursorStyle == .bar && odd?.ligatures == true, "a value of the wrong kind keeps its default")
        expect(decode(#"{"fontSize": 400}"#)?.fontSize == 24 && decode(#"{"fontSize": 1}"#)?.fontSize == 9, "the font size is kept within 9-24")
        expect(decode("[]") == AppSettings(), "a file that is not an object decodes to the defaults")
        let keys = decode(#"{"shortcuts": {"tab.new": "cmd+y", "pane.zoom": ""}, "optionAsMeta": "left"}"#)
        expect(keys?.shortcuts == ["tab.new": "cmd+y", "pane.zoom": ""] && keys?.optionAsMeta == .left, "changed shortcuts and the Option setting are read")
        let oldKeys = decode(#"{"shortcuts": {"sidebar.toggle": "cmd+k", "palette.toggle": ""}}"#)
        let newKeys = decode(#"{"shortcuts": {"tab.close": "cmd+opt+k", "terminal.clear": ""}, "shortcutDefaults": 3}"#)
        let beforeN = decode(#"{"shortcuts": {"tab.new": "cmd+shift+n"}, "shortcutDefaults": 3}"#)
        let afterN = decode(#"{"shortcuts": {"tab.new": "cmd+shift+n"}, "shortcutDefaults": 4}"#)
        let beforeLayout = decode(#"{"shortcuts": {"tab.new": "cmd+opt+n"}, "shortcutDefaults": 4}"#)
        let afterLayout = decode(#"{"shortcuts": {"tab.new": "cmd+opt+n"}, "shortcutDefaults": 5}"#)
        expect(oldKeys?.shortcuts == ["sidebar.toggle": "cmd+k", "terminal.clear": "cmd+opt+k"] && oldKeys?.shortcutDefaults == 5
               && newKeys?.shortcuts == ["tab.close": "cmd+opt+k", "terminal.clear": ""]
               && beforeN?.shortcuts == ["tab.new": "cmd+shift+n", "window.new": ""] && afterN?.shortcuts == ["tab.new": "cmd+shift+n"]
               && beforeLayout?.shortcuts == ["tab.new": "cmd+opt+n", "workspace.newWithLayout": ""] && afterLayout?.shortcuts == ["tab.new": "cmd+opt+n"],
               "shortcuts saved before ⌘K, ⇧⌘N or ⌥⌘N moved are moved over once; newer ones are read as they are")
        let oldFile = FileManager.default.temporaryDirectory.appendingPathComponent("termspace-old-settings-\(UUID().uuidString).json")
        let oldText = #"{"shortcuts": {"sidebar.toggle": "cmd+k", "palette.toggle": "", "tab.new": 5}, "typo": 1}"#
        try? Data(oldText.utf8).write(to: oldFile)
        let loadedOld = load(from: oldFile), reloaded = load(from: oldFile)
        let untouched = (try? String(contentsOf: oldFile, encoding: .utf8)) == oldText
        try? FileManager.default.removeItem(at: oldFile)
        expect(untouched && loadedOld == reloaded && reloaded.shortcuts["terminal.clear"] == "cmd+opt+k",
               "an older file is moved over the same way on every read, and reading never rewrites it")
        let badKeys = decode(#"{"shortcuts": {"tab.new": 5, "pane.zoom": null, "tab.close": "cmd+y"}, "optionAsMeta": "sideways", "fontSize": 15}"#)
        expect(badKeys?.shortcuts == ["tab.close": "cmd+y"] && badKeys?.optionAsMeta == .both && badKeys?.fontSize == 15,
               "a shortcut entry of the wrong kind is skipped and the others are kept; an unknown Option setting keeps the default")
        expect(decode(#"{"shortcuts": 5, "fontSize": 15}"#)?.shortcuts == [:] && decode(#"{"shortcuts": 5, "fontSize": 15}"#)?.fontSize == 15,
               "shortcuts that are not a list at all are no shortcuts")
        var custom = AppSettings()
        custom.appearance = .system
        custom.appTheme = .violet
        custom.fontFamily = "Menlo"
        custom.fontSize = 15
        custom.ligatures = false
        custom.cursorStyle = .block
        custom.cursorBlink = false
        custom.selectionBackground = "#8B5CF6"
        custom.selectionForeground = "white\nkeybind = super+k=quit"
        custom.shortcuts = ["tab.new": "cmd+y\nkeybind = super+k=quit", "pane.zoom": ""]
        custom.optionAsMeta = .left
        custom.claudeTelemetry = true
        expect(decode(#"{"claudeTelemetry": true}"#)?.claudeTelemetry == true && AppSettings().claudeTelemetry == false, "local usage telemetry is off unless switched on, and read when it is")
        let again = (try? JSONEncoder().encode(custom)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        expect(again == custom, "settings survive a save and a load")

        // The config for the defaults: everything the app wrote before, colours moved out
        let builtin = URL(fileURLWithPath: "/tmp/Application Support/a, \"b\"/themes")
        let plain = AppSettings().ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: builtin, extra: "window-vsync = false\n")
        let plainLines = plain.split(separator: "\n").map(String.init)
        for line in ["keybind = clear", #"keybind = super+arrow_right=text:\x05"#, #"keybind = super+arrow_left=text:\x01"#,
                     #"keybind = super+backspace=text:\x15"#, "keybind = alt+arrow_left=esc:b", "keybind = alt+arrow_right=esc:f",
                     "keybind = super+home=scroll_to_top", "keybind = super+end=scroll_to_bottom", "keybind = super+page_up=scroll_page_up",
                     "keybind = super+page_down=scroll_page_down", "keybind = super+arrow_up=jump_to_prompt:-1", "keybind = super+arrow_down=jump_to_prompt:1",
                     #"keybind = alt+¥=text:\x5c"#, "macos-option-as-alt = true",
                     "working-directory = home", "window-padding-x = 14", "window-padding-y = 10", "window-padding-balance = true",
                     "shell-integration = detect", "font-size = 13", "cursor-style = bar", "window-vsync = false"] {
            expect(plainLines.contains(line), "the default config has \"\(line)\"")
        }
        expect(plainLines.contains(#"theme = light:"/tmp/Application Support/a, \"b\"/themes/light.theme",dark:"/tmp/Application Support/a, \"b\"/themes/dark.theme""#),
               "the default config names the built-in themes by full, quoted path")
        for key in ["background", "foreground", "font-family", "font-feature", "cursor-style-blink", "shell-integration-features",
                    "selection-background", "selection-foreground", "palette"] {
            expect(!plainLines.contains { $0.hasPrefix(key + " ") }, "the default config has no \"\(key)\" line")
        }
        expect(plain.hasSuffix("window-vsync = false\n"), "the extra text comes last")
        // A line break in a folder's name must not start a config line of its own.
        let brokenFolder = URL(fileURLWithPath: "/tmp/a\nkeybind = super+k=quit\n/themes")
        let guarded = AppSettings().ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: brokenFolder, extra: "").split(separator: "\n").map(String.init)
        expect(!guarded.contains { $0.hasPrefix("theme =") || $0.contains("super+k") } && guarded.contains("font-size = 13"),
               "a themes folder with a line break in its name gives no theme line and nothing of its own")
        var picked = AppSettings()
        picked.darkTheme = TerminalThemes.names(in: themesDirectory).first
        let pickedLines = picked.ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: brokenFolder, extra: "").split(separator: "\n").map(String.init)
        expect(picked.darkTheme != nil && !pickedLines.contains { $0.hasPrefix("theme =") || $0.contains("super+k") }, "also when one side is a bundled theme")
        // An emoji made of joined parts is not a control character.
        let joined = URL(fileURLWithPath: "/tmp/\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}/themes")
        expect(AppSettings().ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: joined, extra: "").contains("/themes/dark.theme\""),
               "a folder named with a joined emoji is still used")

        // The config for changed settings
        let names = TerminalThemes.names(in: themesDirectory)
        custom.darkTheme = "Dracula"
        custom.lightTheme = "../../etc/passwd"
        let changed = custom.ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: builtin, extra: "").split(separator: "\n").map(String.init)
        for line in ["font-family = Menlo", "font-size = 15", "font-feature = -calt", "font-feature = -liga", "font-feature = -dlig",
                     "cursor-style = block", "cursor-style-blink = false", "shell-integration-features = no-cursor",
                     "selection-background = #8b5cf6", "macos-option-as-alt = left"] {
            expect(changed.contains(line), "the changed config has \"\(line)\"")
        }
        expect(!changed.contains { $0.hasPrefix("selection-foreground") || $0.hasPrefix("keybind = super+k") }, "a colour that is not hex never reaches the config")
        expect(!changed.contains { $0.contains("cmd+y") }, "the app's own shortcuts never reach the terminal's config")
        custom.optionAsMeta = .off
        let off = custom.ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: builtin, extra: "")
        expect(off.contains("\nmacos-option-as-alt = false\n"), "with Option as Meta off the config says so")
        expect(!changed.contains { $0.contains("alt+¥") } && !off.contains("alt+¥"), "the backslash for Option+¥ is only written while both Option keys are Meta")
        let themeLine = changed.first { $0.hasPrefix("theme = ") } ?? ""
        expect(themeLine.contains("dark:\"\(themesDirectory.path)/Dracula\""), "a bundled theme is named by its full path")
        expect(themeLine.contains("light:\"/tmp/") && !themeLine.contains("passwd"), "a theme name that is not a bundled theme falls back to the built-in one")
        var hostile = AppSettings()
        hostile.fontFamily = "Menlo\nkeybind = super+k=quit"
        expect(!hostile.ghosttyConfig(themesDirectory: themesDirectory, builtinThemesDirectory: builtin, extra: "").contains("\nkeybind = super+k"),
               "a line break in the font name cannot start a config line")

        // Built-in terminal themes: each app theme brings its own pair
        let violetFiles = builtinThemeFiles(for: .violet)
        expect(violetFiles[darkThemeFile]?.contains("background = #12101d\nforeground = #f1edfa\n") == true, "Violet's built-in dark terminal theme is the JSON's violet-dark")
        expect(ThemePreview.builtin(dark: true, for: .frost).background.hex == "#0b1220" && ThemePreview.builtin(dark: true, for: .frost).isDark,
               "Frost's built-in dark terminal theme sits on Frost's terminal colour")
        expect((violetFiles[darkThemeFile] ?? "").components(separatedBy: "palette = ").count == 17, "the dark built-in terminal theme carries its 16 colours too")
        for theme in AppTheme.allCases {
            let light = ThemePreview.builtin(dark: false, for: theme)
            expect(!light.isDark && (builtinThemeFiles(for: theme)[lightThemeFile] ?? "").components(separatedBy: "palette = ").count == 17,
                   "\(theme.title)'s built-in light terminal theme is light and has its own 16 colours")
            for dark in [true, false] {
                expect(ThemePreview.builtin(dark: dark, for: theme).background.nsColor == chromeColors(ThemeChoice(rawValue: theme.rawValue) ?? .terminal, terminal: nil, dark: dark).pane,
                       "\(theme.title) \(dark ? "dark" : "light"): a pane and its built-in terminal theme are one surface")
            }
        }

        // The app theme setting
        expect(AppSettings().appTheme == .frost && AppSettings().builtinTheme == .frost, "the default app theme is Frost")
        expect(decode(#"{"appTheme": "violet"}"#)?.appTheme == .violet && decode(#"{"appTheme": "terminal"}"#)?.appTheme == .terminal
               && decode(#"{"appTheme": "plaid"}"#)?.appTheme == .frost && decode(#"{"appTheme": 7}"#)?.appTheme == .frost,
               "an app theme the file names is read; an unknown one is Frost")

        // App colours
        func hexes(_ colors: [NSColor]) -> [String] { colors.map { ThemeColor($0)?.hex ?? "" } }
        let chrome = chromeColors(AppSettings().appTheme, terminal: nil, dark: true)
        let frostGot = hexes([chrome.window, chrome.pane, chrome.strip, chrome.sidebar, chrome.hairline, chrome.text, chrome.muted, chrome.accent, chrome.working,
                              chrome.onAccent, chrome.headerFocused, chrome.chip, chrome.warning])
        expect(frostGot == ["#0b1220", "#0b1220", "#111c2e", "#0e1828", "#26364d", "#eaf2ff", "#9aaec7", "#6ea8ff", "#65d9f4", "#07111f", "#19273d", "#1d3353", "#e6c47a"],
               "the default app colours are Frost dark, token by token (got \(frostGot))")
        // Violet is the JSON's violet family, token by token.
        let violet = chromeColors(.violet, terminal: nil, dark: true)
        let violetGot = hexes([violet.window, violet.pane, violet.hairline, violet.text, violet.muted, violet.accent, violet.strip, violet.activeTab])
        expect(violetGot == ["#12101d", "#12101d", "#3a3151", "#f1edfa", "#ada1c2", "#a78bfa", "#1c1830", "#27213d"],
               "Violet dark is Termspace-Colors.json's violet-dark (got \(violetGot))")
        expect(chromeColors(.terminal, terminal: nil, dark: true) == chrome, "Match terminal theme with the built-in terminal theme is Frost")
        let lightChrome = chromeColors(.frost, terminal: nil, dark: false)
        expect(ThemeColor(lightChrome.window)?.isDark == false && ThemeColor(lightChrome.text)?.isDark == true, "the light app colours are dark text on a light window")
        // Every choice, dark and light: text at 7:1, the two softer levels at 4.5:1, on every
        // surface they are drawn on; and the surfaces step apart, so headers and chips show.
        func faint(_ c: ChromeColors) -> String { c.faintPairs().map { "\($0.level) on \($0.ground) \(String(format: "%.1f", $0.ratio))" }.joined(separator: ", ") }
        for choice in ThemeChoice.allCases {
            for dark in [true, false] {
                let c = chromeColors(choice, terminal: nil, dark: dark), name = "\(choice.title) \(dark ? "dark" : "light")"
                expect(c.faintPairs().isEmpty, "\(name) reads well (\(faint(c)))")
                let steps = [c.pane, c.header, c.headerFocused, c.chip].compactMap { ThemeColor($0)?.rgb }
                expect(steps.count == 4 && zip(steps, steps.dropFirst()).allSatisfy { AppTheme.contrast($0, $1) >= 1.03 },
                       "\(name): pane, header, focused header and chip are each a visible step apart")
            }
        }
        let white = ThemeColor(r: 255, g: 255, b: 255)
        expect(abs(ThemeColor.black.contrast(with: white) - 21) < 0.001 && white.contrast(with: white) == 1, "contrast runs from 1 (the same colour) to 21 (black on white)")

        // Bundled themes
        let parsed = TerminalThemes.all(in: themesDirectory)
        expect(parsed.count >= 50, "at least 50 bundled themes parse (\(parsed.count) of \(names.count))")
        expect(TerminalThemes.preview("Dracula", in: themesDirectory)?.isDark == true, "Dracula is a dark theme")
        expect(TerminalThemes.preview("GitHub Light Default", in: themesDirectory)?.isDark == false, "GitHub Light Default is a light theme")
        // "Match terminal theme" with each bundled theme. A few have a middle-tone background
        // (orange, green, grey) on which not even black or white text reaches 7:1 once a header
        // is a step in front of it; every theme with room for it (10:1 or more) must read well.
        let lightThemes = parsed.filter { !$0.isDark }
        let roomy = parsed.filter { max(AppTheme.contrast(0xFFFFFF, $0.background.rgb), AppTheme.contrast(0x000000, $0.background.rgb)) >= 10 }
        let faintThemes = roomy.filter { !chromeColors(.terminal, terminal: $0, dark: $0.isDark).faintPairs().isEmpty }.map(\.name)
        expect(lightThemes.count >= 3 && roomy.count * 10 >= parsed.count * 9 && faintThemes.isEmpty,
               "every bundled theme with room for it gives readable app colours (\(roomy.count) of \(parsed.count) themes, \(lightThemes.count) light; not readable: \(faintThemes.prefix(5)))")
        if let dracula = TerminalThemes.preview("Dracula", in: themesDirectory) {
            expect(dracula.palette.count == 16 && dracula.palette[1].hex == "#ff5555", "a theme's ANSI colours are read")
            expect(chromeColors(.terminal, terminal: dracula, dark: true).pane == dracula.background.nsColor, "matching the terminal theme, its background becomes the pane colour")
            expect(chromeColors(.frost, terminal: dracula, dark: true) == chrome, "under an app theme, a bundled terminal theme leaves the app colours alone")
        }
        expect(ThemePreview(name: "broken", text: "background = nope\nforeground\n= =\n") == nil, "a malformed theme file is skipped")
        expect(TerminalThemes.preview("no such theme", in: themesDirectory) == nil && TerminalThemes.preview("../themes/Dracula", in: themesDirectory) == nil,
               "only a plain name inside the themes folder is a theme")
        return failures
    }
}
