import AppKit
import SwiftUI

/// The sheet New Workspace shows in a window that has no default layout (and New Workspace with
/// Layout… in any): a row of tiles (the presets, the window's default when it is a copy, the shape
/// of the workspace on screen), the box "Use as default for this window", Open and Cancel. Which
/// tile is picked, and what Open does to the window's default, is `LayoutChoice`'s rule
/// (Layout.swift); this draws it and takes the keys. Nothing here opens a workspace: the window
/// does, with the choice it is handed.
@MainActor
final class LayoutChooser: NSObject {
    let alert = NSAlert()
    /// The pick and the box. Every change draws the tiles again and sets the box.
    private(set) var choice: LayoutChoice { didSet { refresh() } }
    private let tiles = NSHostingView(rootView: LayoutTiles())
    private var monitor: Any?

    /// `folder` = where the workspace's shells will start (Open Folder); nil = home.
    init(folder: String?, choice: LayoutChoice) {
        self.choice = choice
        super.init()
        alert.messageText = folder.map { "New Workspace in “\(FileManager.default.displayName(atPath: $0))”" } ?? "New Workspace"
        // The line names the key the command has now, or none.
        alert.informativeText = "Each pane opens a shell in \(((folder ?? "~") as NSString).abbreviatingWithTildeInPath). Nothing is run. "
            + "With a default, New Workspace opens in it without asking; \(Shortcuts.hint("New Workspace with Layout…", "workspace.newWithLayout")) asks again."
        alert.addButton(withTitle: "Open") // the first button: Return
        alert.addButton(withTitle: "Cancel") // Esc, by its name
        // The alert's own checkbox, so VoiceOver and Keyboard navigation treat it as any other.
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Use as default for this window"
        alert.suppressionButton?.target = self
        alert.suppressionButton?.action = #selector(boxClicked(_:))
        refresh()
        tiles.frame.size = tiles.fittingSize
        alert.accessoryView = tiles
    }

    private func refresh() {
        var view = LayoutTiles()
        view.entries = choice.entries
        view.selected = choice.selected
        view.defaultIndex = choice.defaultIndex
        view.pick = { [weak self] index in self?.choice.pick(index) }
        tiles.rootView = view
        alert.suppressionButton?.state = choice.ticked ? .on : .off
    }

    @objc private func boxClicked(_ sender: NSButton) { choice.ticked = sender.state == .on }

    /// A key press while the sheet is up; nil = used up here. ← and → move the pick (↑ and ↓ too:
    /// it is one row), Space ticks or unticks the box. Every other key goes on, Return and Esc to
    /// the alert (Open, Cancel), and so does every key that is not for this sheet.
    func key(_ event: NSEvent) -> NSEvent? {
        // For this sheet: its own key, or one addressed to the window under it, which AppKit hands
        // to the sheet all the same (measured: a monitor still sees that window on the event).
        // Bare keys only: with ⌘, ⌥ or ⌃ a key is a command's.
        guard event.window === alert.window || event.window?.attachedSheet === alert.window,
              event.modifierFlags.isDisjoint(with: Shortcut.modifiers) else { return event }
        switch event.keyCode {
        case 123, 126: move(-1)
        case 124, 125: move(1)
        // With Keyboard navigation on (System Settings), Space belongs to whatever Tab put the
        // focus on: a tile, the box or a button. Without it nothing in the sheet takes Space. A
        // held Space is one press: its repeats are used up here too, and tick nothing.
        case 49 where !NSApp.isFullKeyboardAccessEnabled: if !event.isARepeat { choice.ticked.toggle() }
        default: return event
        }
        return nil
    }

    private func move(_ by: Int) {
        let before = choice.selected
        choice.move(by)
        guard choice.selected != before else { return }
        // The arrows do not move VoiceOver's cursor, so it is told which tile is picked now.
        // (Announcements are posted for the application, not for a view or a window.)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: choice.entries[choice.selected].name, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Shows the sheet on `window`, or after the sheet that is on it now (Open Folder's panel).
    /// `done` gets the choice as it was when Open was pressed, nil for Cancel.
    func present(on window: NSWindow, done: @escaping (LayoutChoice?) -> Void) {
        // A monitor, as the shortcut recorder's: it sees a key before the sheet's buttons do, so
        // the arrows work wherever the keyboard is in the sheet.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.key(event)
        }
        alert.beginSheetModal(for: window) { [self] response in // the sheet needs this object until it closes
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            done(response == .alertFirstButtonReturn ? choice : nil)
        }
    }
}

/// The chooser's row of tiles: each layout as a small picture of its panes, drawn from the same
/// rectangles the real panes get (`PaneLayout.rects`), over its name. A plain function of what it
/// is given, as `SidebarView` is: the chooser sets a new value on every change.
struct LayoutTiles: View {
    var entries: [(name: String, layout: PaneLayout)] = []
    var selected = 0
    /// The entry that is the window's default: it says so under its name.
    var defaultIndex: Int?
    var pick: (Int) -> Void = { _ in }
    /// The app's colours when this value was made (as `SidebarView.chrome`). The pictures are
    /// drawn in them; the names sit on the sheet itself and take the system's text colours.
    // ponytail: a theme changed in Settings under an open chooser shows here at the next pick;
    // give the chooser an `applyChrome` if that is ever seen.
    var chrome = Palette.current

    static let picture = CGSize(width: 64, height: 42)

    /// What VoiceOver reads as a tile's value.
    static func accessibilityValue(panes: Int, isDefault: Bool) -> String {
        (panes == 1 ? "1 pane" : "\(panes) panes") + (isDefault ? ", this window's default" : "")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                // A button, so with Keyboard navigation on Tab reaches each tile and Space picks it.
                Button { pick(index) } label: { tile(entry, picked: index == selected, isDefault: index == defaultIndex) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.name)
                    .accessibilityValue(Self.accessibilityValue(panes: entry.layout.root.tabCount, isDefault: index == defaultIndex))
                    .accessibilityAddTraits(index == selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Layouts")
    }

    /// The picked tile looks as a selected row does in the app: the active surface inside an accent line.
    private func tile(_ entry: (name: String, layout: PaneLayout), picked: Bool, isDefault: Bool) -> some View {
        let fill = Color(nsColor: picked ? chrome.activeSurface : chrome.elevated)
        let line = Color(nsColor: picked ? chrome.accent : chrome.hairline)
        return VStack(spacing: 4) {
            Canvas { context, size in
                // ponytail: a pane that comes out under 1 pt in this small picture (deep in panes
                // nested one way, as a copy can be) is not drawn, and nothing is drawn outside the
                // picture; draw deep trees with thinner gaps if anyone keeps one.
                let picture = CGRect(origin: .zero, size: size)
                context.clip(to: Path(picture))
                for rect in entry.layout.rects(in: picture.insetBy(dx: 5, dy: 5), gap: 3) where rect.size.width >= 1 && rect.size.height >= 1 {
                    let pane = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 2)
                    context.fill(pane, with: .color(fill))
                    context.stroke(pane, with: .color(line), lineWidth: 1)
                }
            }
            .frame(width: Self.picture.width, height: Self.picture.height)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: chrome.window)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(line, lineWidth: picked ? 2 : 1))
            Text(entry.name).font(.system(size: 11, weight: picked ? .medium : .regular)).foregroundStyle(picked ? Color.primary : Color.secondary)
                .multilineTextAlignment(.center).lineLimit(2).truncationMode(.middle)
            if isDefault { Text("Default").font(.system(size: 10)).foregroundStyle(Color.secondary) }
        }
        .frame(width: Self.picture.width + 12)
        .contentShape(Rectangle())
    }
}
