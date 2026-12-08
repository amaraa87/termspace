import AppKit

/// The look of the app itself: window, sidebar, tabs, title bar and the built-in terminal colours.
/// (A terminal theme picked in Settings is separate and only changes what is inside a terminal.)
/// Each theme has a dark and a light side.
enum AppTheme: String, Codable, CaseIterable, Sendable {
    /// Blue glass, like the app icon. The default.
    case frost
    /// The optional purple family.
    case violet

    var title: String { self == .frost ? "Frost" : "Violet" }

    /// A theme's colours, as 0xRRGGBB: the owner's Termspace-Colors.json
    /// (docs/Termspace-Session-UI), the source of truth, one table per theme and side.
    struct Colors: Equatable {
        /// The window behind everything (and, in every theme, the terminal and pane fill).
        var background: UInt32
        /// The workspaces sidebar.
        var sidebar: UInt32
        /// Cards, pane headers, the status bar, the command palette.
        var surface: UInt32
        /// A step up: the focused pane's header, the search pill, wells.
        var elevated: UInt32
        var border: UInt32
        /// Selected rows and tabs (with a 1 pt accent border).
        var activeSurface: UInt32
        var text: UInt32
        var muted: UInt32
        /// Focus, the selected tab and row, buttons.
        var accent: UInt32
        var accentHover: UInt32
        /// A second hue for states that are not the focus (a terminal at work).
        var secondary: UInt32
        /// Text on an accent-coloured button.
        var onAccent: UInt32
        /// Done, needs attention, failed: always beside a word or a symbol.
        var success: UInt32
        var warning: UInt32
        var error: UInt32
        /// Selected text, in the terminal and in a file shown beside it.
        var selection: UInt32
        var selectionText: UInt32
        var cursor: UInt32
        /// The terminal's own background, which is also a pane's fill.
        var terminal: UInt32
        /// The terminal's 16 ANSI colours.
        var palette: [UInt32]
    }

    func colors(dark: Bool) -> Colors {
        switch (self, dark) {
        case (.frost, true):
            Colors(background: 0x0B1220, sidebar: 0x0E1828, surface: 0x111C2E, elevated: 0x19273D, border: 0x26364D, activeSurface: 0x1D3353, text: 0xEAF2FF, muted: 0x9AAEC7, accent: 0x6EA8FF, accentHover: 0x92BEFF, secondary: 0x65D9F4, onAccent: 0x07111F, success: 0x86D9AA, warning: 0xE6C47A, error: 0xF08A9A, selection: 0x29466E, selectionText: 0xF6FAFF, cursor: 0xA6C9FF, terminal: 0x0B1220,
                   palette: [0x162236, 0xF08A9A, 0x86D9AA, 0xE6C47A, 0x6EA8FF, 0xB29BFA, 0x65D9F4, 0xCDD9EB, 0x617590, 0xFFB3BF, 0xACEDC8, 0xF4DCA5, 0xA6C9FF, 0xD1BFFA, 0xA2ECFA, 0xF6FAFF])
        case (.frost, false):
            Colors(background: 0xF5F8FE, sidebar: 0xEBF1FA, surface: 0xFFFFFF, elevated: 0xE7EFFB, border: 0xCDD9EB, activeSurface: 0xDFEAFE, text: 0x17263C, muted: 0x52657F, accent: 0x2F63D8, accentHover: 0x2452BA, secondary: 0x007E98, onAccent: 0xFFFFFF, success: 0x217B4E, warning: 0x8A6500, error: 0xB73550, selection: 0xCFE0FF, selectionText: 0x17263C, cursor: 0x2F63D8, terminal: 0xF5F8FE,
                   palette: [0x1F2C40, 0xB73550, 0x217B4E, 0x8A6500, 0x2F63D8, 0x794CC2, 0x007E98, 0x64768F, 0x5F718A, 0xCA3556, 0x228653, 0x957000, 0x4177EB, 0x8D62D6, 0x0088A3, 0x8999B0])
        case (.violet, true):
            Colors(background: 0x12101D, sidebar: 0x171426, surface: 0x1C1830, elevated: 0x27213D, border: 0x3A3151, activeSurface: 0x34294D, text: 0xF1EDFA, muted: 0xADA1C2, accent: 0xA78BFA, accentHover: 0xC4B5FD, secondary: 0x65D9F4, onAccent: 0x130F20, success: 0x86D9AA, warning: 0xE6C47A, error: 0xF08A9A, selection: 0x463560, selectionText: 0xF7F3FF, cursor: 0xC4B5FD, terminal: 0x12101D,
                   palette: [0x231D38, 0xF08A9A, 0x86D9AA, 0xE6C47A, 0xA78BFA, 0xE39BF0, 0x65D9F4, 0xD8CCE7, 0x746B85, 0xFFB3BF, 0xACEDC8, 0xF4DCA5, 0xC4B5FD, 0xF2C6F7, 0xA2ECFA, 0xF7F3FF])
        case (.violet, false):
            Colors(background: 0xF8F5FD, sidebar: 0xF0EAF9, surface: 0xFFFFFF, elevated: 0xEDE5F7, border: 0xD8CCE7, activeSurface: 0xE8DDF8, text: 0x261C39, muted: 0x6A5A80, accent: 0x6D46C5, accentHover: 0x5936A8, secondary: 0x007E98, onAccent: 0xFFFFFF, success: 0x217B4E, warning: 0x8A6500, error: 0xB73550, selection: 0xE3D6F8, selectionText: 0x261C39, cursor: 0x6D46C5, terminal: 0xF8F5FD,
                   palette: [0x2D2240, 0xB73550, 0x217B4E, 0x8A6500, 0x6D46C5, 0xA23E9E, 0x007E98, 0x7A6B8F, 0x75658A, 0xCA3556, 0x228653, 0x957000, 0x7F5CCC, 0xB54DB1, 0x0088A3, 0x9C8DAE])
        }
    }

    /// The terminal colours that go with this theme (a Ghostty theme file): the JSON's terminal
    /// block. The terminal sits on the theme's terminal colour, which is also the pane's fill, so a
    /// pane and its terminal are one surface. Colours a program sets itself are not touched.
    func terminalTheme(dark: Bool) -> String {
        let c = colors(dark: dark)
        let palette = c.palette.enumerated().map { "palette = \($0.offset)=\(Self.hex($0.element))" }.joined(separator: "\n")
        return """
        background = \(Self.hex(c.terminal))
        foreground = \(Self.hex(c.text))
        cursor-color = \(Self.hex(c.cursor))
        cursor-text = \(Self.hex(c.terminal))
        selection-background = \(Self.hex(c.selection))
        selection-foreground = \(Self.hex(c.selectionText))
        \(palette)

        """
    }

    // MARK: Colour arithmetic (pure)

    static func hex(_ rgb: UInt32) -> String { String(format: "#%06x", rgb & 0xFFFFFF) }

    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    /// `a` moved `t` of the way toward `b`, channel by channel.
    static func mix(_ a: UInt32, _ b: UInt32, _ t: Double) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let x = Double((a >> shift) & 0xFF), y = Double((b >> shift) & 0xFF)
            return UInt32((x + (y - x) * t).rounded()) & 0xFF
        }
        return channel(16) << 16 | channel(8) << 8 | channel(0)
    }

    /// WCAG contrast ratio between two colours, 1 (none) to 21.
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ rgb: UInt32) -> Double {
            func linear(_ v: UInt32) -> Double {
                let s = Double(v & 0xFF) / 255
                return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Checks that hold for every theme and side; the failed ones come back as text (empty = good).
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        let frost = AppTheme.frost.colors(dark: true), frostLight = AppTheme.frost.colors(dark: false)
        expect([frost.background, frost.sidebar, frost.surface, frost.elevated, frost.border, frost.activeSurface, frost.text, frost.muted, frost.accent,
                frost.secondary, frost.onAccent, frost.terminal, frost.cursor, frost.selection].map(hex)
               == ["#0b1220", "#0e1828", "#111c2e", "#19273d", "#26364d", "#1d3353", "#eaf2ff", "#9aaec7", "#6ea8ff", "#65d9f4", "#07111f", "#0b1220", "#a6c9ff", "#29466e"],
               "Frost dark is Termspace-Colors.json")
        expect([frostLight.background, frostLight.sidebar, frostLight.surface, frostLight.elevated, frostLight.border, frostLight.activeSurface, frostLight.text,
                frostLight.muted, frostLight.accent, frostLight.secondary, frostLight.onAccent, frostLight.terminal, frostLight.cursor, frostLight.selection].map(hex)
               == ["#f5f8fe", "#ebf1fa", "#ffffff", "#e7effb", "#cdd9eb", "#dfeafe", "#17263c", "#52657f", "#2f63d8", "#007e98", "#ffffff", "#f5f8fe", "#2f63d8", "#cfe0ff"],
               "Frost light is Termspace-Colors.json")
        for theme in AppTheme.allCases {
            for dark in [true, false] {
                let c = theme.colors(dark: dark), name = "\(theme.title) \(dark ? "dark" : "light")"
                for (surface, label) in [(c.background, "background"), (c.surface, "surface"), (c.sidebar, "sidebar"), (c.elevated, "elevated"), (c.activeSurface, "active surface")] {
                    expect(contrast(c.text, surface) >= 7, "\(name): text on \(label) is \(String(format: "%.1f", contrast(c.text, surface))):1, want 7")
                    expect(contrast(c.muted, surface) >= 4.5, "\(name): muted text on \(label) is \(String(format: "%.1f", contrast(c.muted, surface))):1, want 4.5")
                    expect(contrast(c.accent, surface) >= 3, "\(name): accent on \(label) is \(String(format: "%.1f", contrast(c.accent, surface))):1, want 3")
                }
                expect(contrast(c.onAccent, c.accent) >= 4.5, "\(name): text on an accent button is \(String(format: "%.1f", contrast(c.onAccent, c.accent))):1, want 4.5")
                let file = theme.terminalTheme(dark: dark)
                expect(file.contains("background = \(hex(c.terminal))") && file.contains("cursor-text = ") && file.components(separatedBy: "palette = ").count == 17
                       && c.palette.count == 16, "\(name): the terminal takes the theme's terminal block")
            }
        }
        // Workspace colours: on each side of both themes they show on the sidebar, a hovered row
        // and a selected row (3:1, as a mark that is not text), and stay apart from the marks the
        // sidebar already draws (the waiting amber, the working colour, the bell's grey) and from
        // each other, by 50 RGB units (straight-line distance; the closest pair is 51). The values
        // are pinned, so two names swapped can't pass.
        func distance(_ a: UInt32, _ b: UInt32) -> Double {
            let d = [16, 8, 0].map { Double(Int((a >> $0) & 0xFF) - Int((b >> $0) & 0xFF)) }
            return (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).squareRoot()
        }
        for theme in AppTheme.allCases {
            for dark in [true, false] {
                let c = theme.colors(dark: dark), name = "\(theme.title) \(dark ? "dark" : "light")"
                for color in WorkspaceColor.allCases {
                    let rgb = color.rgb(dark: dark)
                    for (ground, label) in [(c.sidebar, "sidebar"), (c.elevated, "a hovered row"), (c.activeSurface, "a selected row")] {
                        expect(contrast(rgb, ground) >= 3, "\(name): \(color.title) on \(label) is \(String(format: "%.1f", contrast(rgb, ground))):1, want 3")
                    }
                    for (mark, label) in [(c.warning, "the waiting colour"), (c.secondary, "the working colour"), (c.muted, "the bell's grey")]
                        + WorkspaceColor.allCases.filter({ $0 != color }).map({ ($0.rgb(dark: dark), $0.title) }) {
                        expect(distance(rgb, mark) >= 50, "\(name): \(color.title) is \(Int(distance(rgb, mark))) from \(label), want 50")
                    }
                }
            }
        }
        let pinned = WorkspaceColor.allCases.map { [$0.rgb(dark: true), $0.rgb(dark: false)].map(hex) }
        expect(pinned == [["#f08a9a", "#b73550"], ["#86d9aa", "#217b4e"], ["#6ea8ff", "#2f63d8"], ["#a78bfa", "#6d46c5"], ["#e39bf0", "#a23e9e"]],
               "the workspace colours are Red F08A9A/B73550, Green 86D9AA/217B4E, Blue 6EA8FF/2F63D8, Purple A78BFA/6D46C5, Pink E39BF0/A23E9E (got \(pinned))")
        expect(WorkspaceColor.allCases.map(\.title) == ["Red", "Green", "Blue", "Purple", "Pink"], "the workspace colours' names")
        expect(mix(0x000000, 0xFFFFFF, 0.5) == 0x808080 && mix(0x112233, 0x112233, 0.7) == 0x112233, "mix")
        expect(abs(contrast(0x000000, 0xFFFFFF) - 21) < 0.01 && abs(contrast(0x777777, 0x777777) - 1) < 0.001, "contrast")
        return failed
    }
}

extension WorkspaceColor {
    /// The name in the Colour menu.
    var title: String { rawValue.capitalized }

    /// 0xRRGGBB on the dark or the light side. Each is a value the theme tables already hold, taken
    /// from the same table whatever theme is on, so a saved name is always the colour it says
    /// (Frost's ANSI blue is Violet's purple). None means anything else in the sidebar: not the
    /// warning colour (a session waits), not the working colour, not the bell's grey.
    // ponytail: five hues, the ones the tables have that no sidebar mark uses. A sixth or seventh is
    // one WorkspaceColor case and its dark and light values, here and in `selfCheck`'s pinned line
    // (which they must pass); the layout file already tolerates a colour name it does not know.
    func rgb(dark: Bool) -> UInt32 {
        let frost = AppTheme.frost.colors(dark: dark), violet = AppTheme.violet.colors(dark: dark)
        return switch self {
        case .red: frost.error
        case .green: frost.success
        case .blue: frost.accent
        case .purple: violet.accent
        case .pink: violet.palette[5]
        }
    }
}
