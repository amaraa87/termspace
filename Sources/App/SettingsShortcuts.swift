import AppKit
import SwiftUI

/// The Shortcuts pane of the Settings window: every command with its shortcut, a way to record
/// another, and a search. A plain function of what it is given, like the rest of Settings;
/// `ShortcutsSection` below owns what changes.
struct ShortcutsView: View {
    var settings = AppSettings()
    /// The terminal themes in use, for the window's colours. nil = the built-in one.
    var darkTheme: ThemePreview?
    var lightTheme: ThemePreview?
    /// The id of the command whose next key press becomes its shortcut.
    var recording: String?
    /// A line under one command: why a key was refused, or what a change did to another command.
    var note: (id: String, text: String)?
    var record: (String) -> Void = { _ in }
    var reset: (String) -> Void = { _ in }
    var resetAll: () -> Void = {}

    @State private var search = ""
    @Environment(\.colorScheme) private var scheme

    /// The window wears the app's colours, like the rest of Settings (see `chromeColors`).
    private var chrome: ChromeColors {
        let dark = scheme == .dark
        return chromeColors(settings.appTheme, terminal: dark ? darkTheme : lightTheme, dark: dark)
    }

    /// The line under a command's row, or nil for none. What was just said about it comes first,
    /// then what to press while it records, then what is wrong with the key it has.
    func line(for action: AppAction) -> String? {
        if let note, note.id == action.id { return note.text }
        if recording == action.id { return "Press the new shortcut. Esc cancels, Delete removes the shortcut." }
        let mine = Shortcuts.resolved(settings.shortcuts)[action.id]
        if mine == nil, let wanted = Shortcuts.wanted(action, settings.shortcuts) {
            // Two commands ask for one key in a hand-edited file; the other one has it.
            let holder = Shortcuts.actions.first { $0.id != action.id && Shortcuts.resolved(settings.shortcuts)[$0.id] == wanted }
            return "\(wanted.display) is already \(holder?.title ?? "another command"). Record another key."
        }
        return mine.flatMap(Shortcuts.terminalWarning)
    }

    var body: some View {
        let chrome = self.chrome
        let shortcuts = Shortcuts.resolved(settings.shortcuts)
        let found = { (title: String) in search.isEmpty || title.localizedCaseInsensitiveContains(search) }
        let fixed = Shortcuts.fixed.filter { !["macOS", "the terminal"].contains($0.owner) && !$0.owner.hasPrefix("Switch to Workspace") }
            .map { ($0.owner, $0.shortcut.display) } + [("Switch to Workspace 1 to 9", "⌘1 … ⌘9")]
        let groups = ["Shell", "Workspace", "View", "Window"].map { menu in (menu, Shortcuts.actions.filter { $0.menu == menu && found($0.title) }) }
            .filter { !$0.1.isEmpty }
        let fixedShown = fixed.filter { found($0.0) }
        let terminalShown = Shortcuts.terminalKeys.filter { found($0.does) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Click a shortcut and press the new one.").font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted))
                    .padding(.leading, 2) // in line with the section titles under it
                Spacer()
                SettingsSearchField(prompt: "Search shortcuts", text: $search, chrome: chrome)
                Button("Reset All", action: resetAll)
                    .disabled(settings.shortcuts.isEmpty)
                    .accessibilityLabel("Reset all shortcuts to their defaults")
            }
            .padding(.horizontal, SettingsView.padding).padding(.top, 16).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: SettingsView.sectionGap) {
                    ForEach(groups, id: \.0) { menu, actions in
                        SettingsSection(menu, chrome: chrome) {
                            ForEach(actions, id: \.id) { row($0, shortcuts[$0.id], chrome) }
                        }
                    }
                    if !fixedShown.isEmpty {
                        SettingsSection("Fixed by macOS", chrome: chrome) {
                            ForEach(fixedShown, id: \.0) { fixedRow($0.0, $0.1, chrome) }
                        }
                    }
                    if !terminalShown.isEmpty {
                        SettingsSection("The terminal’s own keys", chrome: chrome) {
                            ForEach(terminalShown, id: \.does) { fixedRow($0.does, $0.shortcut.display, chrome) }
                        }
                    }
                    if groups.isEmpty, fixedShown.isEmpty, terminalShown.isEmpty {
                        Text("No command matches").font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted))
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .padding(.horizontal, SettingsView.padding).padding(.bottom, SettingsView.padding)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The app's accent, in place of the Mac's accent colour.
        .tint(Color(nsColor: chrome.accent))
        // The colour runs up behind the title bar and the tabs; the controls stay below them.
        .background { Color(nsColor: chrome.window).ignoresSafeArea() }
    }

    /// One command: its name, a button to put its shortcut back (only when it was changed), and
    /// its shortcut as a button that starts recording. One element, so the card's hairline goes
    /// above the command and not between it and its line.
    private func row(_ action: AppAction, _ shortcut: Shortcut?, _ chrome: ChromeColors) -> some View {
        let isRecording = recording == action.id
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(action.title).foregroundStyle(Color(nsColor: chrome.text))
                Spacer()
                if settings.shortcuts[action.id] != nil {
                    Button { reset(action.id) } label: { Image(systemName: "arrow.uturn.backward").frame(width: 22, height: 22).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color(nsColor: chrome.muted))
                        .help("Back to the default (\(action.shortcut?.display ?? "none"))")
                        .accessibilityLabel("Reset the shortcut for \(action.title)")
                }
                Button { record(action.id) } label: {
                    Text(isRecording ? "Type shortcut" : shortcut?.display ?? "None")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: shortcut == nil || isRecording ? chrome.muted : chrome.text))
                        .frame(width: Self.keyWidth, height: 22)
                        .background(Color(nsColor: chrome.window), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(Color(nsColor: isRecording ? chrome.accent : chrome.hairline), lineWidth: isRecording ? 2 : 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Shortcut for \(action.title), \(shortcut?.display ?? "none"). Press to change.")
                .accessibilityAddTraits(isRecording ? .isSelected : [])
            }
            .frame(height: Self.rowHeight)
            if let line = line(for: action) {
                Text(line).font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.muted))
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 6)
            }
        }
        .padding(.horizontal, SettingsView.rowInset)
    }

    /// A key nobody can change: what has it, and the key.
    private func fixedRow(_ title: String, _ shortcut: String, _ chrome: ChromeColors) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(shortcut).font(.system(size: 12, weight: .medium)).frame(width: Self.keyWidth)
        }
        .foregroundStyle(Color(nsColor: chrome.muted))
        .frame(height: Self.rowHeight)
        .padding(.horizontal, SettingsView.rowInset)
        .accessibilityElement(children: .combine)
    }

    static let rowHeight: CGFloat = 32
    static let keyWidth: CGFloat = 100
}

/// Hosts the SwiftUI view. A click in it works on the first try even when the window is not key.
final class ShortcutsHost: NSHostingView<ShortcutsView> {
    required init(rootView: ShortcutsView) {
        super.init(rootView: rootView)
        sizingOptions = [] // the window takes each pane's height itself (`SettingsWindowController.fit`)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Owns the Shortcuts pane: swaps it in and out of the Settings window's content, and records
/// shortcuts. Recording takes keys with an event monitor, not a text field: the keyboard never
/// leaves where it was, so there is nothing to hand back, and it works in a window that is not key.
@MainActor
final class ShortcutsSection: NSObject {
    let host = ShortcutsHost(rootView: ShortcutsView())
    /// The id of the command whose next key press becomes its shortcut. nil = not recording.
    private(set) var recording: String?
    private(set) var note: (id: String, text: String)?

    private var settings = AppSettings()
    private var themesDirectory: URL?
    private var apply: ((inout AppSettings) -> Void) -> Void = { _ in }
    private weak var window: NSWindow?
    /// The window's content while another pane is showing (they share one view, `SettingsView`).
    private var otherPanes: NSView?
    private var monitor: Any?

    /// Takes `window`, whose content view right now shows the other panes. `apply` is the
    /// window's own way of changing a setting.
    func install(in window: NSWindow, themesDirectory: URL, apply: @escaping ((inout AppSettings) -> Void) -> Void) {
        self.window = window
        self.themesDirectory = themesDirectory
        self.apply = apply
        otherPanes = window.contentView
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
    }

    /// Whether the window shows Shortcuts (true) or one of the other panes.
    var showsShortcuts: Bool {
        get { window?.contentView === host }
        set {
            guard newValue != showsShortcuts else { return }
            endRecording()
            window?.contentView = newValue ? host : otherPanes
        }
    }

    /// A closed window records nothing, and what was said about the last change is old by the
    /// time it opens again.
    @objc private func windowWillClose() {
        note = nil
        endRecording()
        refresh() // also when not recording: the old line goes now, not at the next change
    }

    /// Shows a new state of the settings.
    func show(_ settings: AppSettings) {
        self.settings = settings
        refresh()
    }

    private func refresh() {
        var view = ShortcutsView()
        view.settings = settings
        if let themesDirectory {
            view.darkTheme = settings.darkTheme.flatMap { TerminalThemes.preview($0, in: themesDirectory) }
            view.lightTheme = settings.lightTheme.flatMap { TerminalThemes.preview($0, in: themesDirectory) }
        }
        view.recording = recording
        view.note = note
        view.record = { [weak self] id in self?.beginRecording(id) }
        view.reset = { [weak self] id in self?.reset(id) }
        view.resetAll = { [weak self] in self?.change([:], note: nil) }
        host.rootView = view
    }

    // MARK: Recording

    /// The next key press in the Settings window becomes the shortcut of the command `id`.
    /// Esc cancels, Delete leaves the command without a shortcut, a click anywhere ends it.
    func beginRecording(_ id: String) {
        endRecording()
        guard Shortcuts.action(id) != nil else { return }
        recording = id
        note = nil
        // A monitor sees a key before the menu bar does, so a key that is a shortcut already
        // (⌘T, even ⌘Q) is recorded and does not run its command.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            return self.recorded(event)
        }
        refresh()
    }

    func endRecording() {
        guard recording != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        refresh()
    }

    /// An event while recording. Returns nil for one that was used up here.
    private func recorded(_ event: NSEvent) -> NSEvent? {
        guard let id = recording else { return event }
        guard event.type == .keyDown else {
            // The click still goes where it was aimed; on another command's key it starts that one.
            endRecording()
            return event
        }
        // Only keys typed into Settings: a key for another window is not meant for the recorder.
        guard event.window === window else { return event }
        let bare = event.modifierFlags.isDisjoint(with: Shortcut.modifiers)
        if bare, event.keyCode == 53 { // Esc
            endRecording()
        } else if bare, event.keyCode == 51 { // Delete
            change(Shortcuts.assign(nil, to: id, in: settings.shortcuts).overrides, note: nil)
        } else if let shortcut = Shortcut(event: event) {
            let result = Shortcuts.assign(shortcut, to: id, in: settings.shortcuts)
            if result.overrides == settings.shortcuts, let why = result.note {
                // Refused: say why and go on recording, so another key can be tried.
                note = (id, why)
                refresh()
            } else {
                change(result.overrides, note: result.note.map { (id, $0) })
            }
        } else {
            note = (id, "That key can’t be a shortcut. If your keyboard layout is not a Latin one, switch to one to record.")
            refresh()
        }
        return nil
    }

    /// Puts a command's default shortcut back. A command that has that key by now loses it.
    func reset(_ id: String) {
        guard let action = Shortcuts.action(id) else { return }
        let result = Shortcuts.assign(action.shortcut, to: id, in: settings.shortcuts)
        change(result.overrides, note: result.note.map { (id, $0) })
    }

    /// Ends recording and saves `overrides` through the window, which redraws this section.
    private func change(_ overrides: [String: String], note: (id: String, text: String)?) {
        self.note = note
        endRecording()
        apply { $0.shortcuts = overrides }
        refresh() // also when nothing changed: the note may have
    }
}
