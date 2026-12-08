import AppKit

/// The sheet behind "Install Claude Code Integration…": the steps as text the user can select,
/// and two buttons that copy the parts that get pasted somewhere (the commands for a terminal,
/// the entry for Claude Code's settings file). The app has already copied the plugin to its own
/// support folder; everything under ~/.claude stays the user's to change.
@MainActor
final class ClaudeCodeSheet: NSObject {
    let alert = NSAlert()
    let copyCommands = NSButton(title: "Copy Commands", target: nil, action: nil)
    let copySettings = NSButton(title: "Copy Settings Entry", target: nil, action: nil)
    private let plugin: URL

    init(plugin: URL) {
        self.plugin = plugin
        super.init()
        alert.messageText = "Claude Code integration"
        alert.informativeText = "The plugin is now at \((plugin.path as NSString).abbreviatingWithTildeInPath). Two steps switch it on; Termspace changes nothing in ~/.claude itself."
        alert.addButton(withTitle: "Done")

        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 560, height: 260))
        text.string = ClaudeCodeIntegration.instructions(pluginAt: plugin)
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.setAccessibilityLabel("Steps to switch on the Claude Code integration")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 34, width: 560, height: 260))
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        for (button, x) in [(copyCommands, 0.0), (copySettings, 150.0)] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = #selector(copy(_:))
            button.sizeToFit()
            button.setFrameOrigin(NSPoint(x: x, y: 0))
        }
        copySettings.setFrameOrigin(NSPoint(x: copyCommands.frame.maxX + 8, y: 0))
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 294))
        box.addSubview(scroll)
        box.addSubview(copyCommands)
        box.addSubview(copySettings)
        alert.accessoryView = box
    }

    @objc private func copy(_ sender: NSButton) {
        let text = sender === copyCommands ? ClaudeCodeIntegration.installCommands(pluginAt: plugin) : ClaudeCodeIntegration.statusLineEntry(pluginAt: plugin)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Shows the sheet on `window`; `done` runs when it closes (the keyboard goes back to the terminal).
    func present(on window: NSWindow, done: @escaping () -> Void) {
        alert.beginSheetModal(for: window) { [self] _ in
            _ = self // the sheet's buttons need this object until it closes
            done()
        }
    }
}
