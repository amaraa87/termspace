import AppKit

/// Workspace › New Task…: the repository, a base branch, the task's name and branch, the folder it
/// gets, what to type at its first prompt, and the exact git command, redrawn as the fields change.
/// Create stays off while a field has a problem. Shaped like `ClaudeCodeSheet`: an alert with an
/// accessory view, so there is never a sheet on a sheet ("Other Folder…" ends this one first).
@MainActor
final class NewTaskSheet: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let repository: NewTask.Repository
    let base = NSPopUpButton()
    let name = NSTextField(string: "")
    let branch = NSTextField(string: "")
    let folder = NSTextField(labelWithString: "")
    let agent = NSPopUpButton()
    let problems = NSTextField(wrappingLabelWithString: "")
    let commands = NSTextField(wrappingLabelWithString: "")
    let copyExact = NSButton(title: "Copy Exact Commands", target: nil, action: nil)
    /// The branch follows the task's name until the user edits it.
    private var branchEdited = false
    /// Where ~/.claude*, ~/.codex*, CLAUDE_CONFIG_DIR and CODEX_HOME are read from; the self-test sets its own.
    var home = NSHomeDirectory(), environment = ProcessInfo.processInfo.environment
    /// The last agent picked, kept like the sidebar's width: a preference, not a setting.
    static let agentKey = "newTaskAgent"
    static let agents = ["None", "claude", "codex"]

    init(repository: NewTask.Repository) {
        self.repository = repository
        super.init()
        alert.messageText = "New Task"
        alert.informativeText = Self.notes(repository)
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Other Folder…")

        let repo = NSTextField(labelWithString: "\(repository.name) — \((repository.main as NSString).abbreviatingWithTildeInPath)")
        for ref in repository.refs { base.addItem(withTitle: ref.short + (ref.track.isEmpty ? "" : "  \(ref.track)")) }
        if let b = repository.base, let i = repository.refs.firstIndex(of: b) { base.selectItem(at: i) }
        base.target = self
        base.action = #selector(changed(_:))
        name.placeholderString = "fix-receipts"
        branch.placeholderString = "follows the task name"
        for field in [name, branch] { field.delegate = self; field.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        name.setAccessibilityLabel("Task name")
        branch.setAccessibilityLabel("Branch")
        agent.addItems(withTitles: Self.agents)
        agent.selectItem(withTitle: UserDefaults.standard.string(forKey: Self.agentKey) ?? "None")
        agent.setAccessibilityLabel("At the first prompt, type")
        problems.textColor = .systemRed
        commands.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        commands.isSelectable = true
        copyExact.bezelStyle = .rounded
        copyExact.target = self
        copyExact.action = #selector(copy(_:))
        // Fixed widths: a wrapping label in a stack otherwise takes what is left, down to nothing.
        for label in [problems, commands] { label.preferredMaxLayoutWidth = 520; label.widthAnchor.constraint(equalToConstant: 520).isActive = true }
        for label in [repo, folder] {
            label.lineBreakMode = .byTruncatingMiddle
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        func title(_ text: String) -> NSTextField { let t = NSTextField(labelWithString: text); t.alignment = .right; return t }
        let grid = NSGridView(views: [
            [title("Repository:"), repo], [title("Base:"), base], [title("Task name:"), name], [title("Branch:"), branch],
            [title("Folder:"), folder], [title("At the first prompt, type:"), agent],
        ])
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        // What the sheet keeps for problem lines and has not used goes to an empty view at the bottom:
        // in gravity areas the stack gave it to the grid or above it, and the fields moved (0.6.3).
        let rest = NSView()
        rest.setContentHuggingPriority(.init(1), for: .vertical)
        let stack = NSStackView(views: [grid, problems, commands, copyExact, rest])
        stack.distribution = .fill
        stack.setCustomSpacing(0, after: copyExact)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.frame = NSRect(x: 0, y: 0, width: 540, height: 10)
        alert.accessoryView = stack
        // Room for three problem lines beside the real commands from the start, so the sheet seldom
        // has to grow while typing: measured once with both filled in, then drawn as it really is.
        refresh()
        problems.stringValue = "-\n-\n-"
        problems.isHidden = false
        fit()
        refresh()
    }

    /// The accessory's height the sheet was last laid out for. Not its frame read back: a layout
    /// pass sizes the stack to its content by itself, which hid every need to grow (0.6.2).
    private(set) var fitted: CGFloat = 0
    /// Holds the accessory `fitted` tall between layouts: without it a layout pass sized the stack to
    /// its content, so the fields moved with every problem line that came or went (0.6.2, 0.6.3).
    /// The empty view at the bottom of the stack takes the room not used.
    private lazy var floor: NSLayoutConstraint = {
        let c = alert.accessoryView!.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        c.isActive = true
        return c
    }()

    /// The alert sizes its accessory by its frame: grown to fit after every change (never shrunk,
    /// so neither the sheet nor its fields move while typing), and laid out again while it is on screen.
    private func fit() {
        guard let stack = alert.accessoryView else { return }
        stack.layoutSubtreeIfNeeded()
        let height = stack.fittingSize.height, grows = height > fitted + 0.5
        if grows { fitted = height; floor.constant = height }
        stack.setFrameSize(NSSize(width: 540, height: fitted))
        guard grows, alert.window.isVisible else { return }
        // Laid out again on screen: the field being typed in keeps the keyboard and its selection.
        let editor = alert.window.firstResponder as? NSTextView, field = editor?.delegate as? NSTextField, selection = editor?.selectedRange()
        alert.layout()
        // Only when the layout took it away: taking it back from a field editor that still has it would end the edit (undo, input method).
        if let field, let selection, alert.window.firstResponder !== editor, alert.window.makeFirstResponder(field) { field.currentEditor()?.selectedRange = selection }
    }

    /// The lines under the title: what changes and what does not.
    static func notes(_ r: NewTask.Repository) -> String {
        var lines = ["The new folder starts from the base as last committed. Nothing in \(r.name) changes, uncommitted work included.",
                     "Hooks are off: a post-checkout hook (husky, Git LFS) does not run. Run its step yourself in the new tab."]
        if !r.filters.isEmpty { lines.append("This repository's filters run during the checkout: \(r.filters.joined(separator: ", ")).") }
        if r.lfs { lines.append("Git LFS files arrive as pointers; nothing is downloaded. In the new tab `git lfs checkout` fills them from this Mac, `git lfs pull` downloads the rest.") }
        return lines.joined(separator: "\n")
    }

    var chosenBase: NewTask.Ref? { repository.refs.indices.contains(base.indexOfSelectedItem) ? repository.refs[base.indexOfSelectedItem] : nil }
    var taskFolder: String { NewTask.folder(main: repository.main, task: name.stringValue, bare: repository.bare) }
    var chosenAgent: String? { agent.indexOfSelectedItem > 0 ? agent.titleOfSelectedItem : nil }
    /// What Create runs, from the fields as they are now.
    var command: NewTask.Command {
        NewTask.add(main: repository.main, branch: branch.stringValue, folder: taskFolder,
                    base: chosenBase ?? NewTask.Ref(name: "refs/heads/main", track: ""))
    }

    /// Every problem with the fields, one sentence each; empty = Create can run.
    var fieldProblems: [String] {
        var out: [String] = []
        if let p = NewTask.taskNameProblem(name.stringValue) { out.append(p) }
        if let p = NewTask.branchProblem(branch.stringValue, existing: repository.refs.filter(\.local).map(\.short)) { out.append(p) }
        if chosenBase == nil { out.append("The repository has no branch to start from.") }
        let folder = taskFolder, shown = (folder as NSString).abbreviatingWithTildeInPath
        if repository.worktrees.contains(where: { $0.path == folder }) {
            out.append("git still lists a worktree at \(shown). Run `git worktree prune` in \(repository.name) first.")
        } else if FileManager.default.fileExists(atPath: folder) {
            out.append("\(shown) already exists. Pick another task name.")
        }
        if [repository.main, folder].contains(where: { NewTask.forbidden($0, home: home, environment: environment) }) {
            out.append("Termspace creates nothing under ~/.claude*, ~/.codex*, CLAUDE_CONFIG_DIR or CODEX_HOME, and the repository or this folder is there.")
        }
        return out
    }

    func refresh() {
        folder.stringValue = name.stringValue.isEmpty ? "" : (taskFolder as NSString).abbreviatingWithTildeInPath
        let found = fieldProblems
        // Nothing typed yet is not a mistake: Create is off, and no red line says so.
        problems.stringValue = name.stringValue.isEmpty ? "" : found.joined(separator: "\n")
        problems.isHidden = problems.stringValue.isEmpty
        commands.stringValue = "In \((repository.main as NSString).abbreviatingWithTildeInPath):\n\(NewTask.display(command))\n\n"
            + "Every git Termspace runs also gets: hooks off, no network, no prompts, no optional locks. Copy Exact Commands shows all of it."
        alert.buttons[0].isEnabled = found.isEmpty
        fit()
    }

    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSTextField === branch { branchEdited = true } else if !branchEdited { branch.stringValue = name.stringValue }
        refresh()
    }

    @objc private func changed(_ sender: Any?) { refresh() }

    @objc private func copy(_ sender: Any?) {
        guard let git = GitChanges.executable else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(NewTask.exactLine(command, git: git), forType: .string)
    }

    /// Shows the sheet on `window`; `done` gets the button clicked.
    func present(on window: NSWindow, done: @escaping (NSApplication.ModalResponse) -> Void) {
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: window) { [self] response in
            if response == .alertFirstButtonReturn { UserDefaults.standard.set(agent.titleOfSelectedItem, forKey: Self.agentKey) }
            done(response)
        }
    }
}

/// Workspace › Remove Task…: what removing the worktree would lose, found before anything runs,
/// the exact commands, and a box for the branch. Remove stays off while something runs here.
@MainActor
final class RemoveTaskSheet: NSObject {
    let alert = NSAlert()
    let removal: NewTask.Removal
    let deleteBranch = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let found = NSTextField(wrappingLabelWithString: "")
    let commands = NSTextField(wrappingLabelWithString: "")

    init(removal: NewTask.Removal, name: String) {
        self.removal = removal
        super.init()
        alert.messageText = "Remove task “\(name)”?"
        alert.informativeText = "Removes \((removal.folder as NSString).abbreviatingWithTildeInPath) and closes this workspace."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].isEnabled = removal.canRemove
        found.stringValue = NewTask.sentences(removal).joined(separator: "\n")
        found.preferredMaxLayoutWidth = 520
        var views: [NSView] = [found]
        if let b = removal.branch {
            deleteBranch.title = "Also delete the branch \(b) (git branch -d deletes it only when it is merged or pushed)"
            deleteBranch.state = .on
            deleteBranch.target = self
            deleteBranch.action = #selector(refresh)
            views.append(deleteBranch)
        }
        commands.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        commands.isSelectable = true
        commands.preferredMaxLayoutWidth = 520
        views.append(commands)
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        alert.accessoryView = stack
        refresh()
        stack.frame = NSRect(x: 0, y: 0, width: 540, height: 10)
        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(NSSize(width: 540, height: stack.fittingSize.height + 40))
    }

    var removesBranch: Bool { removal.branch != nil && deleteBranch.state == .on }
    var steps: [NewTask.Command] {
        [NewTask.remove(main: removal.main, folder: removal.folder)] + (removesBranch ? [NewTask.deleteBranch(main: removal.main, branch: removal.branch!)] : [])
    }

    @objc private func refresh() {
        commands.stringValue = "In \((removal.main as NSString).abbreviatingWithTildeInPath):\n" + steps.map(NewTask.display).joined(separator: "\n")
    }

    func present(on window: NSWindow, done: @escaping (NSApplication.ModalResponse) -> Void) {
        alert.beginSheetModal(for: window) { [self] response in
            _ = self // the sheet's checkbox needs this object until it closes
            done(response)
        }
    }
}
