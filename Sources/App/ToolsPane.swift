import SwiftUI

/// What Settings › Claude Tools is given: every tool found (`ClaudeTools.all`), the pinned commands, and
/// where a change of the pins goes.
struct ToolsPane {
    var tools: [ClaudeTool] = []
    var pinned: [String] = []
    var setPinned: ([String]) -> Void = { _ in }
}

/// Settings › Claude Tools: Claude Code's own commands, your skills and commands, and each plugin's, with
/// a checkbox each. A ticked one is pinned: a button in the sidebar's Claude tools that types its
/// command into the focused Claude Code tab, never run. Add Command pins one the list doesn't have.
struct ToolsPaneView: View {
    let pane: ToolsPane
    let chrome: ChromeColors
    @State private var filter = ""
    @State private var added = ""

    private var muted: Color { Color(nsColor: chrome.muted) }

    var body: some View {
        let known = Set(pane.tools.map(\.command))
        let mine = pane.pinned.filter { !known.contains($0) }
        let shown = pane.tools.filter { filter.isEmpty || $0.command.localizedCaseInsensitiveContains(filter) || $0.summary.localizedCaseInsensitiveContains(filter) }
        let sources = shown.reduce(into: [String]()) { if !$0.contains($1.source) { $0.append($1.source) } }
        VStack(alignment: .leading, spacing: SettingsView.sectionGap) {
            SettingsSection("Pinned", footer: "A ticked tool is a button in the sidebar. A click types its command into the focused tab when Claude Code runs there, never run: Return sends it.",
                            chrome: chrome) {
                SettingsRow("Find", chrome: chrome) {
                    TextField("Name or description", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                }
                SettingsRow("Add Command", note: "One the list doesn't have, such as /review or /plugin:skill.", chrome: chrome) {
                    HStack(spacing: 8) {
                        TextField("/command", text: $added).textFieldStyle(.roundedBorder).frame(maxWidth: 160).onSubmit(add)
                        let candidate = added.trimmingCharacters(in: .whitespaces)
                        Button("Add", action: add).disabled(!ClaudeTools.allowsCommand(candidate) || pane.pinned.contains(candidate))
                    }
                }
            }
            if !mine.isEmpty {
                SettingsSection("Added by you", chrome: chrome) {
                    ForEach(mine, id: \.self) { command in row(ClaudeTool(command: command, summary: "", source: ""), on: true) }
                }
            }
            ForEach(sources, id: \.self) { source in
                SettingsSection(source, chrome: chrome) {
                    ForEach(shown.filter { $0.source == source }) { tool in row(tool, on: pane.pinned.contains(tool.command)) }
                }
            }
        }
    }

    private func row(_ tool: ClaudeTool, on: Bool) -> some View {
        let note = [tool.summary.isEmpty ? nil : tool.summary, tool.off ? "Its plugin is off in Claude Code." : nil].compactMap { $0 }.joined(separator: " ")
        return SettingsRow(tool.command, note: note.isEmpty ? nil : note, chrome: chrome) {
            Toggle(tool.command, isOn: Binding(get: { on }, set: { pin(tool.command, $0) })).labelsHidden().toggleStyle(.checkbox)
        }
    }

    private func pin(_ command: String, _ on: Bool) {
        pane.setPinned(on ? pane.pinned + [command] : pane.pinned.filter { $0 != command })
    }

    private func add() {
        let command = added.trimmingCharacters(in: .whitespaces)
        guard ClaudeTools.allowsCommand(command), !pane.pinned.contains(command) else { return }
        pin(command, true)
        added = ""
    }
}
