import AppKit

/// One keyboard shortcut: a key and the modifier keys held with it.
/// `key` is the character macOS reports for the key with Shift applied and nothing else ("t", "D",
/// "}", "+"), or one of the special keys below. So for letters and symbols Shift lives in the
/// character, and `mods` carries Shift only for keys Shift does not change (Return, the arrows).
/// A menu item written the same way is what AppKit matches a key press against.
struct Shortcut: Hashable {
    let key: String
    let mods: NSEvent.ModifierFlags

    static let modifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    /// Keys with a name in `settings.json` and a symbol on screen. Shift does not change them.
    private static let special: [(name: String, key: String, symbol: String)] = [
        ("left", character(NSLeftArrowFunctionKey), "←"), ("right", character(NSRightArrowFunctionKey), "→"),
        ("up", character(NSUpArrowFunctionKey), "↑"), ("down", character(NSDownArrowFunctionKey), "↓"),
        ("return", "\r", "↩"), ("tab", "\t", "⇥"), ("space", " ", "Space"), ("delete", "\u{7f}", "⌫"),
        ("home", character(NSHomeFunctionKey), "↖"), ("end", character(NSEndFunctionKey), "↘"),
        ("pageup", character(NSPageUpFunctionKey), "⇞"), ("pagedown", character(NSPageDownFunctionKey), "⇟"),
    ]
    private static func character(_ code: Int) -> String { String(UnicodeScalar(code)!) }
    private static func isLetter(_ key: String) -> Bool { key.count == 1 && ("a"..."z").contains(key.lowercased()) }

    /// nil for a key that can't be part of a shortcut: anything but a visible ASCII character or
    /// one of the special keys.
    // ponytail: a key that only types non-Latin letters (a Cyrillic layout) is refused, and so
    // are the F-keys. Translate key codes to a Latin layout if someone needs to record on those.
    init?(key: String, mods: NSEvent.ModifierFlags) {
        var key = key, mods = mods.intersection(Self.modifiers)
        // Shift+Tab arrives as a character of its own.
        if key == "\u{19}" { key = "\t"; mods.insert(.shift) }
        if !Self.special.contains(where: { $0.key == key }) {
            guard key.unicodeScalars.count == 1, let scalar = key.unicodeScalars.first, scalar.value > 0x20, scalar.value < 0x7f else { return nil }
            // A letter with Shift is the capital letter; a symbol already is what Shift made it.
            if Self.isLetter(key), mods.contains(.shift) { key = key.uppercased() }
            mods.remove(.shift)
        }
        self.key = key
        self.mods = mods
    }

    /// From `settings.json`: "cmd+t", "cmd+shift+d" (the same as "cmd+D"), "cmd+}", "ctrl+cmd+]",
    /// "cmd+opt+left", "cmd+shift+return", "cmd+plus". nil for anything else.
    init?(_ text: String) {
        var parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        var mods: NSEvent.ModifierFlags = []
        for part in parts {
            switch part.lowercased() {
            case "cmd", "command": mods.insert(.command)
            case "ctrl", "control": mods.insert(.control)
            case "opt", "option", "alt": mods.insert(.option)
            case "shift": mods.insert(.shift)
            default: return nil
            }
        }
        let named = Self.special.first { $0.name == last.lowercased() }?.key
        let key = named ?? (last.lowercased() == "plus" ? "+" : last)
        // Shift with a symbol is written as the symbol Shift gives ("cmd+}"): which key that is
        // on depends on the keyboard, so "cmd+shift+]" can't be read.
        if mods.contains(.shift), named == nil, !Self.isLetter(key) { return nil }
        self.init(key: key, mods: mods)
    }

    /// From a key press, for the recorder.
    init?(event: NSEvent) {
        // A capital letter here always means Shift: with Caps Lock on and no Shift, a key press
        // still carries the small letter (measured on macOS 27 with an event the system built).
        guard let key = event.charactersIgnoringModifiers else { return nil }
        self.init(key: key, mods: event.modifierFlags)
    }

    /// The shortcut a menu item has. nil = none.
    @MainActor init?(item: NSMenuItem) {
        // A menu item writes the Delete key as backspace (see `menuKey`).
        self.init(key: item.keyEquivalent == "\u{8}" ? "\u{7f}" : item.keyEquivalent, mods: item.keyEquivalentModifierMask)
    }

    private var isCapital: Bool { key != key.lowercased() }
    private var named: (name: String, key: String, symbol: String)? { Self.special.first { $0.key == key } }

    /// The form kept in `settings.json`.
    var text: String {
        var parts: [String] = []
        if mods.contains(.control) { parts.append("ctrl") }
        if mods.contains(.command) { parts.append("cmd") }
        if mods.contains(.option) { parts.append("opt") }
        if mods.contains(.shift) || isCapital { parts.append("shift") }
        parts.append(named?.name ?? (key == "+" ? "plus" : key.lowercased()))
        return parts.joined(separator: "+")
    }

    /// The form shown on screen, modifiers in the order the menu bar uses: "⇧⌘D", "⌘}", "⌥⌘←".
    var display: String {
        (mods.contains(.control) ? "⌃" : "") + (mods.contains(.option) ? "⌥" : "") + (mods.contains(.shift) || isCapital ? "⇧" : "")
            + (mods.contains(.command) ? "⌘" : "") + (named?.symbol ?? key.uppercased())
    }

    /// The key as a menu item wants it. Measured on macOS 27: an item on U+007F never matches the
    /// Delete key, an item on backspace (U+0008) does. And Tab pressed with Shift arrives as a
    /// character of its own (U+0019), so that is what the item must carry.
    var menuKey: String { key == "\u{7f}" ? "\u{8}" : key == "\t" && mods.contains(.shift) ? "\u{19}" : key }

    /// Without ⌘ or ⌃ a key is typing, not a shortcut.
    var hasCommandOrControl: Bool { !mods.isDisjoint(with: [.command, .control]) }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(mods.rawValue)
    }
}

/// One command a shortcut can be given to.
struct AppAction {
    /// Its name in `settings.json`. Never shown.
    let id: String
    /// In the menu bar, the command palette and Settings. (The two sidebar items show what they
    /// would do right now instead; see `AppDelegate.validateMenuItem`.)
    let title: String
    /// The menu it sits in.
    let menu: String
    /// The shortcut it has until the user gives it another. nil = none.
    let shortcut: Shortcut?
    /// The `AppDelegate` method that does it.
    let selector: Selector
    /// Whether a line sits above it in its menu.
    let startsGroup: Bool
}

/// A view that shows a shortcut in a tooltip or a hint. `applyShortcuts` writes them again.
@MainActor
protocol ShortcutHinting {
    func applyShortcuts()
}

extension NSView {
    /// `Shortcuts.current` changed: every view below this one writes its hints again.
    func shortcutsChanged() {
        (self as? ShortcutHinting)?.applyShortcuts()
        subviews.forEach { $0.shortcutsChanged() }
    }
}

/// The app's shortcuts: which commands there are, which keys they have by default, and the rules
/// for changing them. `settings.json` holds only what the user changed.
@MainActor
enum Shortcuts {
    /// Every command that can have a shortcut, in menu order.
    static let actions: [AppAction] = {
        var list: [AppAction] = []
        func add(_ id: String, _ title: String, _ menu: String, _ key: String?, _ selector: Selector, group: Bool = false) {
            list.append(AppAction(id: id, title: title, menu: menu, shortcut: key.flatMap { Shortcut($0) }, selector: selector, startsGroup: group))
        }
        add("window.new", "New Window", "Shell", "cmd+shift+n", #selector(AppDelegate.newWindow(_:)))
        add("tab.new", "New Tab", "Shell", "cmd+t", #selector(AppDelegate.newTab(_:)))
        add("remote.new", "New Remote Connection…", "Shell", "cmd+shift+k", #selector(AppDelegate.newRemoteConnection(_:)))
        add("claude.install", "Install Claude Code Integration…", "Shell", nil, #selector(AppDelegate.installClaudeCodeIntegration(_:)))
        add("pane.splitRight", "Split Right", "Shell", "cmd+d", #selector(AppDelegate.splitRight(_:)))
        add("pane.splitDown", "Split Down", "Shell", "cmd+shift+d", #selector(AppDelegate.splitDown(_:)))
        add("tab.rename", "Rename Tab", "Shell", nil, #selector(AppDelegate.renameTab(_:)), group: true)
        add("terminal.clear", "Clear", "Shell", "cmd+k", #selector(AppDelegate.clearTerminal(_:)))
        add("tab.close", "Close Tab", "Shell", "cmd+w", #selector(AppDelegate.closeTab(_:)), group: true)
        add("pane.close", "Close Pane", "Shell", "cmd+opt+w", #selector(AppDelegate.closePane(_:)))

        add("workspace.new", "New Workspace", "Workspace", "cmd+n", #selector(AppDelegate.newWorkspace(_:)))
        add("workspace.newWithLayout", "New Workspace with Layout…", "Workspace", "cmd+opt+n", #selector(AppDelegate.newWorkspaceWithLayout(_:)))
        add("workspace.openFolder", "Open Folder…", "Workspace", "cmd+o", #selector(AppDelegate.openFolder(_:)))
        add("task.new", "New Task…", "Workspace", nil, #selector(AppDelegate.newTask(_:)))
        add("claude.startHere", "Start Claude Here", "Workspace", nil, #selector(AppDelegate.startClaudeHere(_:)))
        add("codex.startHere", "Start Codex Here", "Workspace", nil, #selector(AppDelegate.startCodexHere(_:)))
        add("workspace.close", "Close Workspace", "Workspace", "cmd+shift+w", #selector(AppDelegate.closeWorkspace(_:)))
        add("task.remove", "Remove Task…", "Workspace", nil, #selector(AppDelegate.removeTask(_:)))
        add("workspace.next", "Next Workspace", "Workspace", "ctrl+cmd+]", #selector(AppDelegate.nextWorkspace(_:)), group: true)
        add("workspace.previous", "Previous Workspace", "Workspace", "ctrl+cmd+[", #selector(AppDelegate.previousWorkspace(_:)))
        add("workspace.moveToNewWindow", "Move Workspace to New Window", "Workspace", nil, #selector(AppDelegate.moveWorkspaceToNewWindow(_:)), group: true)

        add("palette.toggle", "Command Palette…", "View", "cmd+/", #selector(AppDelegate.toggleCommandPalette(_:)))
        add("sidebar.toggle", "Show or Hide Sidebar", "View", "cmd+b", #selector(AppDelegate.toggleSidebar(_:)), group: true)
        add("sidebar.move", "Move Sidebar to the Other Side", "View", nil, #selector(AppDelegate.moveSidebar(_:)))
        add("document.open", "Open File Beside…", "View", "cmd+shift+o", #selector(AppDelegate.openDocumentPanel(_:)))
        add("inspector.toggle", "Show or Hide Inspector", "View", "cmd+opt+b", #selector(AppDelegate.toggleInspector(_:)))
        add("font.bigger", "Bigger Text", "View", "cmd+plus", #selector(AppDelegate.biggerText(_:)), group: true)
        add("font.smaller", "Smaller Text", "View", "cmd+-", #selector(AppDelegate.smallerText(_:)))
        add("font.reset", "Actual Text Size", "View", "cmd+0", #selector(AppDelegate.actualTextSize(_:)))
        add("tab.next", "Next Tab", "View", "cmd+}", #selector(AppDelegate.nextTab(_:)), group: true)
        add("tab.previous", "Previous Tab", "View", "cmd+{", #selector(AppDelegate.previousTab(_:)))
        add("pane.focusLeft", "Focus Left Pane", "View", "cmd+opt+left", #selector(AppDelegate.focusLeft(_:)), group: true)
        add("pane.focusRight", "Focus Right Pane", "View", "cmd+opt+right", #selector(AppDelegate.focusRight(_:)))
        add("pane.focusUp", "Focus Pane Above", "View", "cmd+opt+up", #selector(AppDelegate.focusUp(_:)))
        add("pane.focusDown", "Focus Pane Below", "View", "cmd+opt+down", #selector(AppDelegate.focusDown(_:)))
        add("pane.next", "Next Pane", "View", "cmd+]", #selector(AppDelegate.nextPane(_:)))
        add("pane.previous", "Previous Pane", "View", "cmd+[", #selector(AppDelegate.previousPane(_:)))
        add("pane.zoom", "Zoom Pane", "View", "cmd+shift+return", #selector(AppDelegate.zoomPane(_:)), group: true)
        add("tab.moveNext", "Move Tab to Next Group", "View", "ctrl+cmd+right", #selector(AppDelegate.moveTabToNextGroup(_:)), group: true)
        add("tab.movePrevious", "Move Tab to Previous Group", "View", "ctrl+cmd+left", #selector(AppDelegate.moveTabToPreviousGroup(_:)))

        add("window.close", "Close Window", "Window", nil, #selector(AppDelegate.closeWindow(_:)))
        return list
    }()

    static func action(_ id: String?) -> AppAction? { actions.first { $0.id == id } }

    /// Keys that are never given to a command, and who has them: the macOS conventions the menu
    /// bar carries as they are, four keys macOS takes before any app sees them, and two the
    /// terminal takes before the menu bar does. The menu's fixed items take their key from here.
    static let fixed: [(shortcut: Shortcut, owner: String)] = (
        [("cmd+,", "Settings…"), ("cmd+h", "Hide Termspace"), ("cmd+opt+h", "Hide Others"), ("cmd+q", "Quit Termspace"),
         ("cmd+z", "Undo"), ("cmd+shift+z", "Redo"), ("cmd+x", "Cut"), ("cmd+c", "Copy"), ("cmd+v", "Paste"), ("cmd+a", "Select All"),
         ("cmd+m", "Minimize"), ("ctrl+cmd+f", "Enter Full Screen"), ("cmd+f", "Find…"), ("cmd+g", "Find Next"), ("cmd+shift+g", "Find Previous")]
            + (1...9).map { ("cmd+\($0)", "Switch to Workspace \($0)") }
            + [("cmd+tab", "macOS"), ("cmd+shift+tab", "macOS"), ("cmd+space", "macOS"), ("cmd+`", "macOS"), ("ctrl+return", "the terminal"), ("ctrl+/", "the terminal")]
    ).compactMap { text, owner in Shortcut(text).map { ($0, owner) } }

    static func fixedOwner(_ shortcut: Shortcut) -> String? {
        // The terminal takes Return with ⌃ before the menu bar sees it, whatever else is held
        // (`TerminalSurfaceView.performKeyEquivalent`): a command on such a key would never run.
        if shortcut.key == "\r", shortcut.mods.contains(.control) { return "the terminal" }
        return fixed.first { $0.shortcut == shortcut }?.owner
    }
    static func fixedShortcut(_ owner: String) -> Shortcut? { fixed.first { $0.owner == owner }?.shortcut }

    /// The keys the generated terminal config binds itself (`AppSettings.ghosttyConfig`), and
    /// what each does there.
    static let terminalKeys: [(shortcut: Shortcut, does: String)] = [
        ("cmd+left", "Start of the line"), ("cmd+right", "End of the line"), ("cmd+delete", "Delete to the start of the line"),
        ("opt+left", "Back one word"), ("opt+right", "Forward one word"),
        ("cmd+up", "Previous prompt"), ("cmd+down", "Next prompt"),
        ("cmd+home", "Top of the scrollback"), ("cmd+end", "Bottom of the scrollback"),
        ("cmd+pageup", "Up one page"), ("cmd+pagedown", "Down one page"),
    ].compactMap { text, does in Shortcut(text).map { ($0, does) } }

    /// Non-nil for a shortcut that takes a key away from the terminal: one the terminal binds
    /// itself, or any key without ⌘ (programs get those). The menu bar sees a key first, so a
    /// command on such a key wins.
    static func terminalWarning(_ shortcut: Shortcut) -> String? {
        if let own = terminalKeys.first(where: { $0.shortcut == shortcut }) {
            return "The terminal uses this key (\(own.does.lowercased())). It will stop doing that."
        }
        return shortcut.mods.contains(.command) ? nil : "Programs in the terminal use this key. They will stop getting it."
    }

    /// The shortcuts in use right now. The app sets it at launch and after every change in
    /// Settings; hints and tooltips read from it.
    static var current = resolved([:])

    /// The shortcut `action` asks for: what `settings.json` gives it when that can be used, else
    /// its default. "" in the file = none. A value that can't be read, a key that is not a
    /// shortcut (no ⌘ or ⌃) and a fixed key all count as not given.
    static func wanted(_ action: AppAction, _ overrides: [String: String]) -> Shortcut? {
        guard let text = overrides[action.id] else { return action.shortcut }
        if text.isEmpty { return nil }
        guard let shortcut = Shortcut(text), shortcut.hasCommandOrControl, fixedOwner(shortcut) == nil else { return action.shortcut }
        return shortcut
    }

    /// Overrides written against older defaults (`from` = their `shortcutDefaults`): every key
    /// the user gave a command keeps doing what it did. 1 → 2 (2026-11-12): ⌘K moved from the
    /// palette to Clear (which had ⌥⌘K) and the palette got ⌘/. 2 → 3: Open File Beside got ⇧⌘O.
    /// 3 → 4 (2026-11-13): New Window got ⇧⌘N. 4 → 5 (2026-11-16): New Workspace with Layout got ⌥⌘N.
    nonisolated static func migrated(_ old: [String: String], from version: Int = 1) -> [String: String] {
        var new = old
        func elsewhere(_ id: String, _ text: String) -> Bool { old.contains { $0.key != id && Shortcut($0.value) == Shortcut(text) } }
        // A key the user gave another command before it became a new command's default stays theirs.
        if version < 5, old["workspace.newWithLayout"] == nil, elsewhere("workspace.newWithLayout", "cmd+opt+n") { new["workspace.newWithLayout"] = "" }
        if version < 4, old["window.new"] == nil, elsewhere("window.new", "cmd+shift+n") { new["window.new"] = "" }
        if version < 3, old["document.open"] == nil, elsewhere("document.open", "cmd+shift+o") { new["document.open"] = "" }
        guard version < 2 else { return new }
        // Another command took ⌘K: Clear keeps the ⌥⌘K it had, unless that went to a command too.
        if old["terminal.clear"] == nil, elsewhere("terminal.clear", "cmd+k") {
            new["terminal.clear"] = elsewhere("terminal.clear", "cmd+opt+k") ? "" : "cmd+opt+k"
        }
        // Clear was emptied to free ⌥⌘K for another command: it takes its new ⌘K, when that is free.
        if old["terminal.clear"] == "", elsewhere("terminal.clear", "cmd+opt+k"), !elsewhere("terminal.clear", "cmd+k") { new["terminal.clear"] = nil }
        // Another command took ⌘/: it keeps it, and the palette goes without.
        if old["palette.toggle"] == nil, elsewhere("palette.toggle", "cmd+/") { new["palette.toggle"] = "" }
        // The palette was emptied to free ⌘K for another command: it takes ⌘/, when that is free.
        if old["palette.toggle"] == "", elsewhere("palette.toggle", "cmd+k"), !elsewhere("palette.toggle", "cmd+/") { new["palette.toggle"] = nil }
        return new
    }

    /// Each command's shortcut for the overrides in `settings.json`, by id. A command without
    /// one is left out. When two commands ask for the same key, the first in menu order has it.
    static func resolved(_ overrides: [String: String]) -> [String: Shortcut] {
        var out: [String: Shortcut] = [:], taken = Set<Shortcut>()
        for action in actions {
            if let shortcut = wanted(action, overrides), taken.insert(shortcut).inserted { out[action.id] = shortcut }
        }
        return out
    }

    /// ⌘+ is ⇧⌘= on most keyboards, and people press ⌘= without the Shift. So while Bigger Text
    /// has its default key and nothing else is on ⌘=, a hidden second menu item takes that too.
    static func biggerTwin(_ resolved: [String: Shortcut]) -> Shortcut? {
        guard let twin = Shortcut("cmd+="), resolved["font.bigger"] == action("font.bigger")?.shortcut, !resolved.values.contains(twin) else { return nil }
        return twin
    }

    /// What giving `shortcut` to the command `id` does: the overrides afterwards, and a line to
    /// show the user. nil = no shortcut. A key that can't be given changes nothing and the line
    /// says why. A key another command had moves here, and that command is left without one.
    static func assign(_ shortcut: Shortcut?, to id: String, in overrides: [String: String]) -> (overrides: [String: String], note: String?) {
        guard let action = action(id) else { return (overrides, nil) }
        var out = overrides
        // Only what differs from the default is kept in the file.
        func set(_ action: AppAction, _ shortcut: Shortcut?) { out[action.id] = shortcut == action.shortcut ? nil : shortcut?.text ?? "" }
        guard let shortcut else { set(action, nil); return (out, nil) }
        if let owner = fixedOwner(shortcut) { return (overrides, "\(shortcut.display) is kept for \(owner).") }
        guard shortcut.hasCommandOrControl else { return (overrides, "A shortcut needs ⌘ or ⌃.") }
        let holder = resolved(overrides).first { $0.key != id && $0.value == shortcut }.flatMap { self.action($0.key) }
        // Every other command that asks for this key lets go of it, not only the one that has it:
        // one that lost it to the holder (a hand-edited file) would otherwise take it now.
        for other in actions where other.id != id && wanted(other, overrides) == shortcut { set(other, nil) }
        set(action, shortcut)
        return (out, holder.map { "Was \($0.title). That command has no shortcut now." })
    }

    /// "New Tab (⌘T)" for a tooltip; only the title when the command has no shortcut.
    static func hint(_ title: String, _ id: String, in shortcuts: [String: Shortcut] = current) -> String {
        shortcuts[id].map { "\(title) (\($0.display))" } ?? title
    }

    /// Checks of the table and the rules above. Empty = all good; otherwise one line per thing
    /// that is wrong.
    static func selfCheck() -> [String] {
        var failures: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }
        let defaults = actions.compactMap(\.shortcut), plain = resolved([:])
        func key(_ text: String) -> Shortcut? { Shortcut(text) }

        // The table
        expect(Set(actions.map(\.id)).count == actions.count, "every command has its own id")
        expect(Set(defaults).count == defaults.count && plain.count == defaults.count, "no two commands share a default shortcut")
        expect(defaults.allSatisfy { fixedOwner($0) == nil }, "no default is a fixed macOS key")
        expect(defaults.allSatisfy { terminalWarning($0) == nil }, "no default takes a key from the terminal")
        expect(defaults.allSatisfy { $0.mods.contains(.command) }, "every default has ⌘")

        // Overrides saved before ⌘K went to Clear and the palette to ⌘/
        let movedK = resolved(migrated(["sidebar.toggle": "cmd+k", "palette.toggle": ""]))
        expect(movedK["sidebar.toggle"] == key("cmd+k") && movedK["terminal.clear"] == key("cmd+opt+k") && movedK["palette.toggle"] == key("cmd+/"),
               "a command the user gave ⌘K keeps it; Clear keeps ⌥⌘K and the palette gets ⌘/")
        let movedOptK = resolved(migrated(["tab.close": "cmd+opt+k", "terminal.clear": ""]))
        expect(movedOptK["tab.close"] == key("cmd+opt+k") && movedOptK["terminal.clear"] == key("cmd+k"), "Clear emptied to free ⌥⌘K takes ⌘K")
        let bothK = resolved(migrated(["sidebar.toggle": "cmd+k", "tab.close": "cmd+opt+k", "palette.toggle": "", "terminal.clear": ""]))
        expect(bothK["sidebar.toggle"] == key("cmd+k") && bothK["tab.close"] == key("cmd+opt+k") && bothK["terminal.clear"] == nil, "both keys taken: Clear stays without")
        let bothTaken = resolved(migrated(["sidebar.toggle": "cmd+k", "tab.close": "cmd+opt+k"]))
        expect(bothTaken["tab.close"] == key("cmd+opt+k") && bothTaken["terminal.clear"] == nil, "both keys given away: Clear takes neither")
        let movedO = resolved(migrated(["pane.zoom": "cmd+shift+o"], from: 2))
        expect(movedO["pane.zoom"] == key("cmd+shift+o") && movedO["document.open"] == nil && resolved(migrated([:], from: 2))["document.open"] == key("cmd+shift+o"),
               "a command the user gave ⇧⌘O keeps it from Open File Beside")
        let movedSlash = resolved(migrated(["inspector.toggle": "cmd+/"]))
        expect(movedSlash["inspector.toggle"] == key("cmd+/") && movedSlash["palette.toggle"] == nil, "a command the user gave ⌘/ keeps it from the palette")
        let movedN = resolved(migrated(["tab.new": "cmd+shift+n"], from: 3))
        expect(movedN["tab.new"] == key("cmd+shift+n") && movedN["window.new"] == nil && resolved(migrated([:], from: 3))["window.new"] == key("cmd+shift+n")
               && migrated(["pane.zoom": "cmd+shift+o"], from: 3) == ["pane.zoom": "cmd+shift+o"],
               "a command the user gave ⇧⌘N keeps it from New Window; an override written after ⇧⌘O moved is left alone")
        expect(migrated([:]).isEmpty && migrated(["tab.new": "cmd+y"]) == ["tab.new": "cmd+y"], "other overrides are left as they are")
        expect(actions.allSatisfy { NSStringFromSelector($0.selector).hasSuffix(":") && AppDelegate.instancesRespond(to: $0.selector) },
               "every command names a method the app has")
        expect(fixed.count == 30 && terminalKeys.count == 11, "every fixed and terminal key in the lists can be read (\(fixed.count), \(terminalKeys.count))")

        // The text and display forms
        expect(key("cmd+shift+d") == key("cmd+D") && key("cmd+shift+d") != key("cmd+d") && key("CMD+Shift+D")?.text == "cmd+shift+d",
               "\"cmd+shift+d\" and \"cmd+D\" are the same shortcut, and not \"cmd+d\"")
        for text in ["cmd+t", "cmd+shift+d", "cmd+}", "ctrl+cmd+]", "cmd+opt+left", "cmd+shift+return", "cmd+plus", "ctrl+tab", "ctrl+shift+tab",
                     "cmd+delete", "cmd+space", "cmd+pageup", "cmd+-", "cmd+,", "cmd+/"] {
            expect(key(text)?.text == text, "\"\(text)\" reads back as written (got \(key(text)?.text ?? "nothing"))")
        }
        expect(defaults.allSatisfy { key($0.text) == $0 }, "every default survives being written and read")
        let shown = ["cmd+t": "⌘T", "cmd+shift+d": "⇧⌘D", "cmd+}": "⌘}", "cmd+opt+left": "⌥⌘←", "cmd+shift+return": "⇧⌘↩", "cmd+plus": "⌘+",
                     "ctrl+cmd+]": "⌃⌘]", "ctrl+shift+tab": "⌃⇧⇥", "cmd+delete": "⌘⌫", "cmd+opt+k": "⌥⌘K", "cmd+/": "⌘/"]
        for (text, want) in shown { expect(key(text)?.display == want, "\"\(text)\" shows as \(want) (got \(key(text)?.display ?? "nothing"))") }
        for garbage in ["", "t+cmd+", "cmd+", "cmd++", "hyper+t", "cmd+shift+]", "cmd+tt", "cmd+é", "cmd+f5", "+"] {
            expect(key(garbage) == nil, "\"\(garbage)\" is not a shortcut")
        }
        expect(key("cmd+delete")?.menuKey == "\u{8}" && key("cmd+D")?.menuKey == "D", "a menu item gets the Delete key as backspace and Shift as a capital")
        expect(key("ctrl+shift+tab")?.menuKey == "\u{19}" && key("ctrl+tab")?.menuKey == "\t", "a menu item gets Shift+Tab as the character that key sends")

        // From key presses, as the recorder sees them
        func press(_ characters: String, _ flags: NSEvent.ModifierFlags) -> Shortcut? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                             characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0).flatMap { Shortcut(event: $0) }
        }
        expect(press("D", [.command, .shift]) == key("cmd+shift+d") && press("d", [.command, .capsLock]) == key("cmd+d")
               && press("}", [.command, .shift]) == key("cmd+}") && press("\u{19}", [.control, .shift]) == key("ctrl+shift+tab")
               && press("\r", [.command, .shift, .numericPad]) == key("cmd+shift+return")
               && press(String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .option, .function, .numericPad]) == key("cmd+opt+left"),
               "a key press is read as the shortcut it is")
        expect(press("д", [.command]) == nil && press(String(UnicodeScalar(NSF5FunctionKey)!), [.command]) == nil, "a key outside ASCII is not recorded")

        // What settings.json can change
        expect(resolved(["tab.new": "cmd+y"])["tab.new"] == key("cmd+y") && !resolved(["tab.new": "cmd+y"]).values.contains(key("cmd+t")!), "an override moves a shortcut")
        expect(resolved(["pane.zoom": ""])["pane.zoom"] == nil && resolved(["tab.rename": "cmd+r"])["tab.rename"] == key("cmd+r"), "\"\" clears a shortcut, and a command without one can get one")
        expect(resolved(["no.such.command": "cmd+y", "tab.new": "nonsense", "tab.close": "f", "pane.close": "shift+a"]) == plain,
               "an unknown command, a value that is not a shortcut and a key without ⌘ or ⌃ are ignored")
        expect(resolved(["tab.new": "cmd+q", "tab.close": "cmd+1", "pane.close": "ctrl+return"]) == plain, "a fixed key is never given to a command")
        expect(resolved(["tab.new": "ctrl+cmd+return", "tab.close": "ctrl+shift+return", "pane.close": "ctrl+opt+return"]) == plain
               && assign(key("ctrl+cmd+return"), to: "tab.new", in: [:]) == ([:], "⌃⌘↩ is kept for the terminal.")
               && resolved(["tab.new": "cmd+opt+return"])["tab.new"] == key("cmd+opt+return"),
               "Return with ⌃ belongs to the terminal whatever else is held; without ⌃ it can be a shortcut")
        let clash = resolved(["tab.close": "cmd+t"])
        expect(clash["tab.new"] == key("cmd+t") && clash["tab.close"] == nil, "of two commands on one key the first in menu order keeps it")
        expect(resolved(["tab.next": "ctrl+tab"])["tab.next"] == key("ctrl+tab"), "a key with ⌃ and no ⌘ can be a shortcut")

        // Warnings
        expect(["ctrl+c", "ctrl+r", "cmd+left", "cmd+delete", "cmd+pageup"].allSatisfy { key($0).flatMap(terminalWarning) != nil } && terminalWarning(key("cmd+t")!) == nil,
               "⌃C, ⌃R and ⌘← are flagged as the terminal's keys, ⌘T is not")
        expect(biggerTwin(plain) == key("cmd+=") && biggerTwin(resolved(["font.bigger": "cmd+y"])) == nil && biggerTwin(resolved(["tab.new": "cmd+="])) == nil,
               "⌘= also makes text bigger, until either key is given to something else")

        // Recording
        let moved = assign(key("cmd+d"), to: "tab.new", in: [:])
        expect(moved.overrides == ["tab.new": "cmd+d", "pane.splitRight": ""] && moved.note == "Was Split Right. That command has no shortcut now.",
               "a key another command had moves, and the line says so")
        let back = assign(key("cmd+t"), to: "tab.new", in: moved.overrides)
        expect(back.overrides == ["pane.splitRight": ""] && back.note == nil, "recording the default again drops the override")
        expect(assign(key("cmd+q"), to: "tab.new", in: [:]) == ([:], "⌘Q is kept for Quit Termspace."), "a fixed key is refused and the line says whose it is")
        expect(assign(key("shift+a"), to: "tab.new", in: [:]).note == "A shortcut needs ⌘ or ⌃." && assign(key("opt+p"), to: "tab.new", in: [:]).overrides.isEmpty,
               "a key without ⌘ or ⌃ is refused")
        expect(assign(nil, to: "tab.new", in: [:]).overrides == ["tab.new": ""] && assign(nil, to: "tab.rename", in: ["tab.rename": "cmd+r"]).overrides.isEmpty,
               "clearing writes \"\", or nothing for a command that has no default")
        // A hand-edited file: Close Tab asks for ⌘T and loses it to New Tab. Giving ⌘T to Next
        // Tab must not hand it to Close Tab instead.
        let latent = assign(key("cmd+t"), to: "tab.next", in: ["tab.close": "cmd+t"])
        expect(resolved(latent.overrides)["tab.next"] == key("cmd+t") && resolved(latent.overrides)["tab.close"] == nil && latent.note?.hasPrefix("Was New Tab.") == true,
               "a recorded key goes to the command it was recorded for, whoever else asked for it")
        expect(hint("New Tab", "tab.new", in: plain) == "New Tab (⌘T)" && hint("Rename Tab", "tab.rename", in: plain) == "Rename Tab", "a hint shows the shortcut, or only the title")
        return failures
    }
}
