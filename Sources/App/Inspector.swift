import AppKit
import SwiftUI

// The inspector: the column on the window's other side from the workspaces, with the owner's
// three tabs (docs/Termspace-Session-UI): Session (usage, steps, subagents, changes,
// integrations), Git (the repository's changes and a read-only diff) and Tools (skills, plugins,
// MCP servers). Every label comes from `SessionPresentation`; this file only lays them out.

/// What the inspector shows. A plain value: the app makes a new one whenever something changes.
struct InspectorState: Equatable {
    var tab = InspectorTab.session
    var snapshot: ClaudeSessionSnapshot?
    /// What Claude Code's status line last said in that tab (limits, cost, exact context use).
    var status: ClaudeStatus?
    /// The tab sent a notification nobody has looked at: Claude is waiting for an answer.
    var waiting = false
    /// The tab reports that it is working.
    var working = false
    /// To the minute: which plan windows are still open.
    var now = Date()
    /// The inspected tab's other sources (Codex, a remote status, telemetry); `make` ranks them.
    var extras = SessionExtras()
    /// What the newest look at the inspected tab's folder found. nil = still reading.
    var gitLook: GitChanges.Look?
    var git: GitStatus? { if case .repository(let status) = gitLook { status } else { nil } }
    /// A git that can run was found on this Mac.
    var gitAvailable = GitChanges.executable != nil
    /// The changed file whose diff is shown, and the diff once read.
    var gitSelected: String?
    var gitDiff: String?
    /// The diff takes the wider review width.
    var gitExpanded = false
    /// The inspected tab: its folder ("~/x"), the host of a remote one, its title.
    var folder: String?
    var remoteHost: String?
    var tabTitle: String?
    /// The inspected tab is pinned (the inspector stays on it while the keyboard moves): its name.
    var pinned: String?
    /// Folded sections ("collapsed.usage") and opened details ("open.tokens"), as the user left them.
    var flags: Set<String> = []
    /// The Tools tab's search.
    var query = ""
    /// The newest request to scroll to a section (the serial makes a repeated one a new request).
    struct Jump: Equatable { var section: InspectorSection; var serial: Int }
    var jump: Jump?
    /// The self-test's design-preview pictures: made from the brief's sample session, and say so.
    var preview = false
    /// A file open beside the terminals: it takes the column until closed (DocumentViewer.swift).
    var document: OpenDocument?

    var presentation: SessionPresentation {
        .make(snapshot: snapshot, status: status, git: git, waiting: waiting, working: working,
              folder: folder, remoteHost: remoteHost, tabTitle: tabTitle, extras: extras, now: now)
    }
    func on(_ flag: String) -> Bool { flags.contains(flag) }
}

struct InspectorView: View {
    var state = InspectorState()
    var select: (InspectorTab) -> Void = { _ in }
    /// To a tab and a section in it (a summary row, "Open diff").
    var jump: (InspectorTab, InspectorSection?) -> Void = { _, _ in }
    /// Folds a section or opens a detail (see `InspectorState.flags`).
    var toggle: (String) -> Void = { _ in }
    var setQuery: (String) -> Void = { _ in }
    /// A changed file was clicked (nil = the open diff was closed).
    var selectFile: (GitFile?) -> Void = { _ in }
    var pin: () -> Void = {}
    var unpin: () -> Void = {}
    var expandReview: () -> Void = {}
    /// Opens a file beside the terminals (a path relative to the inspected tab's folder works too).
    var openFile: (String) -> Void = { _ in }
    var closeDocument: () -> Void = {}
    /// Opens the Claude Code setup sheet (plan limits come only from the status line).
    var openSetup: () -> Void = {}
    /// The app's colours when this value was made (see `SidebarView.chrome`).
    var chrome = Palette.current

    /// Where the tab bar sits (the self-test clicks its buttons).
    static let tabBarInset: CGFloat = 10
    static let tabBarTop: CGFloat = 8
    static let tabBarHeight: CGFloat = 38

    var text: Color { Color(nsColor: chrome.text) }
    var secondary: Color { Color(nsColor: chrome.secondary) }
    var muted: Color { Color(nsColor: chrome.muted) }
    var accent: Color { Color(nsColor: chrome.accent) }
    var hairline: Color { Color(nsColor: chrome.hairline) }
    /// Cards on the window's ground (surface), wells a step up (elevated), and selected rows and
    /// tabs (active surface with an accent border): Termspace-Colors.json's roles.
    var card: Color { Color(nsColor: chrome.surface) }
    var well: Color { Color(nsColor: chrome.elevated) }
    var active: Color { Color(nsColor: chrome.activeSurface) }
    var ground: Color { Color(nsColor: chrome.window) }
    var success: Color { Color(nsColor: chrome.success) }
    var warning: Color { Color(nsColor: chrome.warning) }
    var danger: Color { Color(nsColor: chrome.danger) }
    /// The theme's second hue (a terminal at work).
    var working: Color { Color(nsColor: chrome.working) }
    /// Claude Code's own mark colour, for its provider icon only.
    static let claude = Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)

    var body: some View {
        let p = state.presentation
        VStack(spacing: 0) {
            if let document = state.document {
                DocumentView(doc: document, v: self)
            } else {
                tabBar
                switch state.tab {
                case .git: GitTab(v: self, p: p)
                case .session, .tools:
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                if state.tab == .session { SessionTab(v: self, p: p) } else { ToolsTab(v: self, p: p) }
                            }
                            .padding(.horizontal, 12).padding(.bottom, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .id(state.tab) // its own scroll view per tab: one picked by hand opens at its top
                        // On a new jump, and also when this scroll view was just made by it (another tab before).
                        .task(id: state.jump) {
                            guard let jump = state.jump else { return }
                            // Laid out first; a newer jump (or none) cancels this one, which then does nothing.
                            guard (try? await Task.sleep(for: .milliseconds(60))) != nil, !Task.isCancelled else { return }
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(jump.section.rawValue, anchor: .top) }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ground)
        .overlay(alignment: .bottomTrailing) {
            if state.preview {
                Text("Design preview").font(.system(size: 11, weight: .semibold)).foregroundStyle(accent)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(accent.opacity(0.16))).padding(10)
                    .accessibilityLabel("Design preview: sample data, not a real session")
            }
        }
    }

    // MARK: Tab bar

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(InspectorTab.allCases) { tab in
                let selected = tab == state.tab
                Button { select(tab) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.symbol).font(.system(size: 13))
                        Text(tab.title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    }
                    .foregroundStyle(selected ? text : secondary)
                    .frame(maxWidth: .infinity).frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 7).fill(selected ? active : .clear))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? accent : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 9).fill(card))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(hairline))
        .frame(height: Self.tabBarHeight)
        .padding(.horizontal, Self.tabBarInset).padding(.top, Self.tabBarTop).padding(.bottom, 10)
    }

    // MARK: Building blocks

    /// A section: icon, title, an optional summary on the right, and a fold chevron.
    func card<Content: View>(_ section: InspectorSection, _ symbol: String, _ title: String, trailing: String? = nil,
                             @ViewBuilder content: () -> Content) -> some View {
        let folded = state.on("collapsed.\(section.rawValue)")
        return VStack(alignment: .leading, spacing: 0) {
            Button { toggle("collapsed.\(section.rawValue)") } label: {
                HStack(spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(secondary).frame(width: 20)
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(text)
                    Spacer(minLength: 6)
                    if let trailing { Text(verbatim: trailing).font(.system(size: 12).monospacedDigit()).foregroundStyle(secondary).lineLimit(1) }
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(muted)
                        .rotationEffect(.degrees(folded ? -90 : 0))
                }
                .padding(.horizontal, 12).frame(height: 40).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)\(trailing.map { ", \($0)" } ?? "")")
            .accessibilityHint(folded ? "Shows this section" : "Folds this section")
            if !folded {
                VStack(alignment: .leading, spacing: 9) { content() }
                    .padding(.horizontal, 12).padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(hairline))
        .id(section.rawValue)
    }

    func badge(_ title: String, _ tint: Color) -> some View {
        Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(tint.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(tint.opacity(0.45)))
    }

    /// A chip; without an action it is a plain label (nothing to press).
    @ViewBuilder func chip(_ symbol: String, _ title: String, action: (() -> Void)? = nil) -> some View {
        let label = HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11))
            Text(verbatim: title).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(secondary)
        .padding(.horizontal, 8).frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(well))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(hairline))
        if let action { Button(action: action) { label }.buttonStyle(.plain) } else { label }
    }

    func note(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
    }

    /// The provider's icon: Claude Code's asterisk in its mark colour, a plain sparkle for another
    /// tool (no other brand's colours), a terminal otherwise.
    func providerIcon(_ p: SessionPresentation, size: CGFloat = 20) -> some View {
        Image(systemName: p.provider == nil ? "terminal" : p.provider == .claudeCode ? "asterisk" : "sparkle")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(p.provider == .claudeCode ? Self.claude : secondary)
            .frame(width: size + 6)
            .accessibilityLabel(p.provider?.rawValue ?? "Terminal")
    }

    /// "Following focus" (a click pins the session), or "Pinned · name" with Unpin.
    func followControl(prefix: String? = nil) -> some View {
        Group {
            if let pinned = state.pinned {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(warning)
                        Text(verbatim: "Pinned · \(pinned)").font(.system(size: 12)).foregroundStyle(text).lineLimit(1).truncationMode(.middle)
                    }
                    Button("Unpin", action: unpin).buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(accent)
                }
                .padding(.horizontal, 9).frame(height: 26)
                .overlay(Capsule().strokeBorder(warning.opacity(0.6)))
                .help("The inspector and the status bar stay on this session while the keyboard moves.")
            } else {
                Button(action: pin) {
                    HStack(spacing: 6) {
                        Circle().fill(accent).frame(width: 7, height: 7)
                        Text(verbatim: (prefix.map { "\($0) · " } ?? "") + "Following focus").font(.system(size: 12)).foregroundStyle(secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 10).frame(height: 26)
                    .overlay(Capsule().strokeBorder(hairline))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Shows the terminal with the keyboard. Click to pin this session.")
            }
        }
    }

    /// "4 files · +126 −24" with the sums coloured; no sums when no file has counts, "+" after partial ones.
    static func changes(_ p: SessionPresentation, _ v: InspectorView, separator: String) -> Text {
        if p.uniqueFiles == 0 { return Text("No changes").foregroundColor(v.secondary) }
        let files = Text(verbatim: p.uniqueFiles == 1 ? "1 file" : "\(p.uniqueFiles)\(p.filesCut ? "+" : "") files").foregroundColor(v.secondary)
        guard p.countsKnown else { return files }
        return files + Text(verbatim: separator).foregroundColor(v.secondary) + Text(verbatim: "+\(p.added)").foregroundColor(v.success)
            + Text(verbatim: " −\(p.removed)").foregroundColor(v.danger) + Text(verbatim: p.countsPartial ? "+" : "").foregroundColor(v.secondary)
    }

    static func toolSymbol(_ tool: String) -> String {
        if tool.hasPrefix("mcp__") { return "cube" }
        return switch tool {
        case "Bash", "Shell": "terminal"
        case "Read": "doc.text"
        case "Edit", "MultiEdit": "pencil"
        case "Write": "square.and.pencil"
        case "Grep": "magnifyingglass"
        case "Glob": "doc.on.doc"
        case "Agent", "Task": "point.3.connected.trianglepath.dotted"
        case "Skill": "graduationcap"
        case "WebFetch", "WebSearch": "globe"
        case "Workflow": "flowchart"
        default: "hammer"
        }
    }
}

// MARK: - Session

private struct SessionTab: View {
    let v: InspectorView
    let p: SessionPresentation

    var body: some View {
        HStack(spacing: 8) {
            v.providerIcon(p, size: 20)
            Text(verbatim: p.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(v.text).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 6)
            v.followControl()
        }
        .padding(.vertical, 2)
        if p.provider == nil {
            v.card(.usage, "terminal", "Session") {
                // A remote tab's host sends figures only through the plugin installed there (ClaudeStatus.frame).
                v.note(p.remote ? "Remote telemetry unavailable: no Claude Code figures from \(p.machine). With the Termspace plugin installed there, they show while Claude Code runs."
                                : "AI session metrics are unavailable for this terminal. Run claude or codex here and its context and steps show up.")
                row("cpu", p.remote ? "Remote host" : "Machine", p.machine)
                if let folder = p.folder { row("folder", "Folder", folder) }
            }
        } else {
            if let stale = p.staleNote(now: v.state.now) { v.note(stale) }
            UsageCard(v: v, p: p)
            if p.shows(.steps) { StepsCard(v: v, p: p) }
            if p.shows(.subagents) { AgentsCard(v: v, p: p) }
            if let note = p.unsupportedNote(in: [.steps, .subagents, .integrations]) { v.note(note) }
        }
        ChangesCard(v: v, p: p)
        if p.provider != nil && p.shows(.integrations) { IntegrationsCard(v: v, p: p) }
    }

    private func row(_ symbol: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(v.secondary).frame(width: 16)
            Text(title).font(.system(size: 13)).foregroundStyle(v.secondary)
            Spacer(minLength: 6)
            Text(verbatim: value).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

private struct UsageCard: View {
    let v: InspectorView
    let p: SessionPresentation

    // The top part follows Claude's own Usage screen: the context window as a coloured bar with
    // its legend, then the plan's windows as bars, then a heads-up when the pace runs out first.
    var body: some View {
        v.card(.usage, "gauge.with.dots.needle.33percent", "Usage") {
            context
            limits
            v.hairline.frame(height: 1).padding(.vertical, 2)
            if p.provider == .codex { codexTokens } else { tokens }
            if let cost = p.cost {
                HStack {
                    Text("Estimated cost").font(.system(size: 13)).foregroundStyle(v.secondary)
                    Spacer()
                    Text(verbatim: String(format: "$%.2f", cost)).font(.system(size: 13).monospacedDigit()).foregroundStyle(v.text)
                }
                .help("Claude Code's own estimate for this session; not your plan's bill.")
            }
            if p.telemetryState != nil { telemetry }
        }
    }

    /// Claude Code's own OpenTelemetry counter, below everything the transcript and the status line
    /// gave and never added to it.
    @ViewBuilder private var telemetry: some View {
        v.hairline.frame(height: 1).padding(.vertical, 2)
        if let headline = p.telemetryHeadline(now: v.state.now) {
            Text(verbatim: headline).font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(v.text)
                .help("Claude Code's own OpenTelemetry token counter for this session, since it started with telemetry on. "
                      + "Earlier turns of a resumed session are not in it, so it can be lower than the transcript total.")
            VStack(alignment: .leading, spacing: 4) {
                ForEach(p.telemetryRows) { row in
                    HStack {
                        Text(verbatim: row.title).font(.system(size: 12)).foregroundStyle(v.secondary).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        Text(verbatim: row.value).font(.system(size: 12).monospacedDigit()).foregroundStyle(v.secondary).fixedSize()
                    }
                    .padding(.leading, row.indented ? 12 : 0)
                }
            }
            .padding(.leading, 8)
        } else if let note = p.telemetryNote {
            v.note(note)
        }
    }

    @ViewBuilder private var context: some View {
        let split = p.contextSplit, folded = v.state.on("collapsed.contextParts")
        Button { v.toggle("collapsed.contextParts") } label: {
            HStack(spacing: 6) {
                Text("Context window").font(.system(size: 13, weight: .semibold)).foregroundStyle(v.text).lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: p.contextPercent.map { "\($0)% used" } ?? "—").font(.system(size: 13).monospacedDigit()).foregroundStyle(v.secondary).fixedSize()
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(v.muted).rotationEffect(.degrees(folded ? -90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("The current context window: a snapshot, not a running total. Click to show or hide what it holds.")
        bar(ContextSplit.barParts(split, fraction: p.contextFraction))
        Text(verbatim: p.contextCaption).font(.system(size: 11).monospacedDigit()).foregroundStyle(v.muted).fixedSize(horizontal: false, vertical: true)
        if !folded {
            if let split {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(split.parts) { part in
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 2).fill(color(part.kind)).frame(width: 8, height: 8)
                            Text(verbatim: ContextSplit.title(part.kind, compacted: split.compacted)).font(.system(size: 12)).foregroundStyle(v.text).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 4)
                            Text(verbatim: ContextSplit.text(part)).font(.system(size: 12).monospacedDigit()).foregroundStyle(v.secondary).fixedSize()
                        }
                        .help(ContextSplit.help(part.kind, compacted: split.compacted))
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.top, 2)
            }
            v.note(contextDetail)
        }
    }

    /// The parts side by side, each its share of the window, on the meter's track (the free space).
    /// Without a window size or a percentage the track stays empty: a full bar would say it is full.
    private func bar(_ parts: [ContextSplit.Part]) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(v.hairline)
                HStack(spacing: 0) {
                    ForEach(parts) { part in
                        // A part too small to see still shows as a sliver.
                        Rectangle().fill(color(part.kind)).frame(width: max(geo.size.width * min(max(part.share ?? 0, 0), 1), part.share == nil ? 0 : 2))
                    }
                }
                .frame(width: geo.size.width, alignment: .leading)
                .clipShape(Capsule())
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }

    private func color(_ kind: ContextSplit.Kind) -> Color {
        switch kind {
        case .messages, .used: v.accent
        case .memory: v.warning
        case .skills: v.success
        case .mcp: v.muted
        case .system, .start: v.working
        case .free: v.hairline
        }
    }

    private var contextDetail: String {
        var parts: [String] = []
        parts.append(p.contextSize.map { "Capacity \(InspectorFormat.tokens($0)) tokens." } ?? "Capacity not reported yet.")
        parts.append(p.contextSource(statusLine: v.state.status?.contextUsedPercent != nil))
        parts.append("Compaction lowers it; the session's token total below never goes down.")
        return parts.joined(separator: " ")
    }

    @ViewBuilder private var limits: some View {
        switch p.limitsNote {
        case .shown:
            let rows = p.planRows
            // By place: two windows can share a label (Codex can report two of one length).
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                if i == 0 || rows[i - 1].group != row.group {
                    Text(verbatim: row.group).font(.system(size: 12, weight: .semibold)).foregroundStyle(v.secondary).padding(.top, 4)
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(verbatim: row.label).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(verbatim: "\(row.percent)% used").font(.system(size: 13).monospacedDigit()).foregroundStyle(v.secondary).fixedSize()
                    }
                    planBar(row)
                    if let resets = row.resetsAt {
                        Text(verbatim: "Resets " + InspectorFormat.clock(resets, now: v.state.now)).font(.system(size: 11)).foregroundStyle(v.muted)
                    }
                }
                .help("\(row.label): a usage window of your plan, for the account \(p.provider?.rawValue ?? "the tool") is signed in with; not this session's context."
                      + (row.resetsAt.map { " Resets \(InspectorFormat.clock($0, now: v.state.now)) (\(TimeZone.current.identifier))." } ?? ""))
                .accessibilityElement(children: .combine)
            }
            ForEach(p.headsUp(now: v.state.now), id: \.self) { line in
                (Text("Heads up. ").fontWeight(.semibold) + Text(verbatim: line)).font(.system(size: 12)).foregroundStyle(v.text)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                    .help("A projection: it assumes the pace since the window began goes on.")
            }
            if let source = p.limitsSource(now: v.state.now) { v.note(source) }
        case .needsSetup, .reset, .notReported:
            if let gap = p.limitsGap {
                HStack(spacing: 8) {
                    v.note(gap.text)
                    if gap.offersSetup {
                        Spacer(minLength: 4)
                        Button("Set Up…", action: v.openSetup).controlSize(.small)
                    }
                }
            }
        }
    }

    /// A plan window's bar in its tone (the footer's rule), on a track of the same hue.
    private func planBar(_ row: SessionPresentation.PlanRow) -> some View {
        let tint = row.tone == .danger ? v.danger : row.tone == .warning ? v.warning : v.accent
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.22))
                Capsule().fill(tint).frame(width: max(6, geo.size.width * min(max(Double(row.percent) / 100, 0), 1)))
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var tokens: some View {
        let include = v.state.on("open.includeSubagents")
        let main = p.mainTokens ?? TokenUsage()
        let shown = include ? (p.allTokens ?? main) : main
        Button { v.toggle("open.tokens") } label: {
            HStack {
                Text(include ? "All session tokens" : "Main session tokens").font(.system(size: 13)).foregroundStyle(v.text)
                Spacer()
                Text(verbatim: p.mainTokens == nil ? "—" : InspectorFormat.tokens(shown.total)).font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(v.text)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(v.muted)
                    .rotationEffect(.degrees(v.state.on("open.tokens") ? 0 : -90))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Every reply of the session counted once, cache reads and writes included. It never goes down.")
        if v.state.on("open.tokens") && p.mainTokens == nil {
            v.note("Not reported yet: no reply of this session has been read.").padding(.leading, 8)
        } else if v.state.on("open.tokens") {
            VStack(alignment: .leading, spacing: 4) {
                part("Input", shown.input)
                part("Output", shown.output)
                part("Cache read", shown.cacheRead)
                part("Cache write", shown.cacheWrite)
                if p.advisorTokens.total > 0 && !include { part("Advisor (not in the total)", p.advisorTokens.total) }
                if include { v.note("Main, its advisor calls, and every subagent with theirs; each reply counted once.") }
                Toggle("Include subagents", isOn: Binding(get: { include }, set: { _ in v.toggle("open.includeSubagents") }))
                    .toggleStyle(.checkbox).font(.system(size: 12)).foregroundStyle(v.secondary).padding(.top, 2)
            }
            .padding(.leading, 8)
        }
    }

    /// Codex's own counts: input includes the cached part and output the reasoning, so those are shown as parts.
    @ViewBuilder private var codexTokens: some View {
        Button { v.toggle("open.tokens") } label: {
            HStack {
                Text("Session tokens").font(.system(size: 13)).foregroundStyle(v.text)
                Spacer()
                Text(verbatim: p.codexTokens.map { InspectorFormat.tokens($0.total) } ?? "—").font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(v.text)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(v.muted)
                    .rotationEffect(.degrees(v.state.on("open.tokens") ? 0 : -90))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Codex's own running total for the session's main thread, input and output. Subagent threads are not added. It never goes down.")
        if v.state.on("open.tokens") {
            if let t = p.codexTokens {
                VStack(alignment: .leading, spacing: 4) {
                    part("Input", t.input)
                    part("  of which cached", t.cachedInput)
                    part("Output", t.output)
                    part("  of which reasoning", t.reasoningOutput)
                    v.note("Codex's own \"tokens used\": \(InspectorFormat.tokens(t.blended)) (the input not read from the cache, plus the output).")
                }
                .padding(.leading, 8)
            } else {
                v.note("Not reported yet: Codex has counted no reply of this session.").padding(.leading, 8)
            }
        }
    }

    private func part(_ title: String, _ value: Int) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(v.secondary)
            Spacer()
            Text(verbatim: InspectorFormat.tokens(value)).font(.system(size: 12).monospacedDigit()).foregroundStyle(v.secondary)
        }
    }
}

private struct StepsCard: View {
    let v: InspectorView
    let p: SessionPresentation

    var body: some View {
        v.card(.steps, "checklist", "Steps", trailing: p.planSummary) {
            if !p.transcriptRead {
                v.note(p.sessionNote ?? "Nothing read from this session's transcript yet.")
            } else if p.plan.isEmpty {
                v.note("No reported plan")
                if let activity = p.activity {
                    HStack(spacing: 8) {
                        Image(systemName: p.activityBusy ? "circle.dashed" : "moon.zzz").font(.system(size: 13))
                            .foregroundStyle(p.activityBusy ? v.accent : v.muted).frame(width: 18)
                        Text(verbatim: activity).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                ForEach(p.recent) { step in
                    Button { if let path = step.path { v.openFile(path) } } label: {
                        HStack(spacing: 8) {
                            Image(systemName: InspectorView.toolSymbol(step.tool)).font(.system(size: 12)).foregroundStyle(v.secondary).frame(width: 18)
                            Text(verbatim: step.title).font(.system(size: 12.5))
                                .foregroundStyle(step.state == .failed ? v.danger : step.path != nil ? v.text : v.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            toolState(step.state)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(step.path == nil)
                    .help(step.path.map { "Open \(($0 as NSString).lastPathComponent) beside the terminal" } ?? "")
                }
            } else {
                ForEach(p.plan) { step in
                    HStack(spacing: 10) {
                        icon(step.state)
                        Text(verbatim: step.title).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 6)
                        Text(label(step.state)).font(.system(size: 12)).foregroundStyle(step.state == .inProgress ? v.accent : v.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func label(_ state: SessionTask.Status) -> String {
        switch state { case .completed: "Done"; case .inProgress: "In progress"; case .pending: "Pending" }
    }

    private func icon(_ state: SessionTask.Status) -> some View {
        Group {
            switch state {
            case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(v.success)
            case .inProgress: Image(systemName: "circle.dashed").foregroundStyle(v.accent)
            case .pending: Image(systemName: "circle").foregroundStyle(v.muted)
            }
        }
        .font(.system(size: 15)).frame(width: 18)
    }

    private func toolState(_ state: SessionStep.State) -> some View {
        Group {
            switch state {
            case .running: Image(systemName: "circle.dashed").foregroundStyle(v.accent).help("Running")
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(v.success).help("Done")
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(v.danger).help("Failed")
            }
        }
        .font(.system(size: 12))
    }
}

private struct AgentsCard: View {
    let v: InspectorView
    let p: SessionPresentation

    var body: some View {
        let all = v.state.on("open.allAgents")
        v.card(.subagents, "point.3.connected.trianglepath.dotted", "Subagents", trailing: p.agents.isEmpty ? nil : p.agentsSummary) {
            if p.agents.isEmpty { v.note(p.transcriptRead ? "No subagents in this session." : "Nothing read from this session's transcript yet.") }
            ForEach(all ? p.agents : Array(p.agents.prefix(6))) { agent in
                Button { v.toggle("open.agent.\(agent.id)") } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "square.stack.3d.up").font(.system(size: 13)).foregroundStyle(v.secondary).frame(width: 18)
                        Text(verbatim: agent.name).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1)
                        HStack(spacing: 4) {
                            Image(systemName: agent.running ? "circle.dashed" : agent.finished ? "checkmark.circle.fill" : agent.failed ? "xmark.circle"
                                  : agent.stopped ? "stop.circle" : "pause.circle")
                                .font(.system(size: 11))
                            Text(verbatim: agent.running ? "Running" : agent.finished ? "Done" : agent.failed ? "Failed" : agent.stopped ? "Stopped"
                                 : agent.quietFor.map { "No activity for \(InspectorFormat.duration($0).components(separatedBy: " ").first ?? "")" } ?? "No activity yet").font(.system(size: 12))
                        }
                        .foregroundStyle(agent.running ? v.accent : agent.finished ? v.success : agent.failed ? v.danger : v.secondary)
                        .help(agent.running || agent.finished ? "" : agent.failed ? "Its workflow recorded that it ended with an error."
                              : agent.stopped ? (agent.inWorkflow ? "Its workflow ended before it returned." : "Interrupted with the turn it was part of.")
                              : agent.quietFor == nil ? "Its transcript has not been written yet."
                              : "Not marked finished, and nothing written since: it may be in a long tool call, or it ended without saying so.")
                        Spacer(minLength: 4)
                        Text(verbatim: "\(InspectorFormat.tokens(agent.tokens)) tokens").font(.system(size: 12).monospacedDigit()).foregroundStyle(v.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                if v.state.on("open.agent.\(agent.id)") {
                    VStack(alignment: .leading, spacing: 3) {
                        if !agent.task.isEmpty { Text(verbatim: agent.task).font(.system(size: 12)).foregroundStyle(v.text).fixedSize(horizontal: false, vertical: true) }
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            let facts = [agent.model, agent.started.map { "started " + InspectorFormat.age(context.date.timeIntervalSince($0)) }].compactMap { $0 }
                            if !facts.isEmpty { Text(verbatim: facts.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(v.muted) }
                        }
                        v.note("Tokens are this agent's own replies. Its context share is not reported, and it has no terminal of its own.")
                    }
                    .padding(.leading, 26)
                }
            }
            if p.agents.count > 6 {
                Button(all ? "Show fewer" : "Show all \(p.agents.count)") { v.toggle("open.allAgents") }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(v.accent)
            }
        }
    }
}

private struct ChangesCard: View {
    let v: InspectorView
    let p: SessionPresentation

    var body: some View {
        v.card(.changes, "arrow.triangle.branch", "Changes") {
            if p.gitKnown {
                HStack(spacing: 8) {
                    v.chip("arrow.triangle.branch", p.branch ?? p.commit.map { "detached \($0)" } ?? "no commit") { v.jump(.git, nil) }
                        .help(p.branch == nil ? "Detached at a commit. Opens Git." : "What this repository has checked out. Opens Git; nothing is switched.")
                        .layoutPriority(1)
                    changes.font(.system(size: 12.5).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.85).help(p.countsHelp)
                    Spacer(minLength: 4)
                    Button { v.jump(.git, nil) } label: {
                        HStack(spacing: 4) {
                            Text("Open diff")
                            Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(v.text)
                        .padding(.horizontal, 9).frame(height: 24)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(v.accent.opacity(0.8)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                v.note(GitTab.emptyText(v.state).detail)
            }
        }
    }

    private var changes: Text { InspectorView.changes(p, v, separator: " · ") }
}

private struct IntegrationsCard: View {
    let v: InspectorView
    let p: SessionPresentation

    var body: some View {
        v.card(.integrations, "puzzlepiece.extension", "Integrations") {
            if p.shows(.skills) { row("graduationcap", "Skills", p.skillsText, .skills) }
            if p.shows(.plugins) { row("powerplug", "Plugins", p.pluginsText, .plugins) }
            if p.shows(.mcp) { row("cube", "MCP", p.mcpText, .mcp) }
            Button { v.jump(.tools, nil) } label: {
                HStack(spacing: 4) {
                    Text("View session tools")
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 12.5)).foregroundStyle(v.secondary)
            }
            .buttonStyle(.plain).padding(.top, 2)
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String, _ section: InspectorSection) -> some View {
        Button { v.jump(.tools, section) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(v.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(v.text)
                    Text(verbatim: detail).font(.system(size: 11.5)).foregroundStyle(v.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(v.muted)
            }
            .padding(.horizontal, 10).frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 8).fill(v.well))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(v.hairline))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(detail)")
    }
}

// MARK: - Git

private struct GitTab: View {
    let v: InspectorView
    let p: SessionPresentation

    /// The title and line for every state without a repository list.
    static func emptyText(_ state: InspectorState) -> (title: String, detail: String) {
        if let host = state.remoteHost { return ("Remote folder", "Git is read only for local folders; this tab runs on \(host).") }
        switch state.gitLook {
        case nil: return ("Reading the repository…", "Reading the repository…")
        case .timedOut: return ("The repository is too slow to read", "git status took more than 5 seconds here. Open the Git tab again to retry.")
        case .notRepository: return ("Not a git repository", "This terminal's folder is not in a git repository.")
        default: return state.gitAvailable ? ("Git could not read this folder", "git did not run or reported an error.")
                                           : ("Git is not installed", "Install the Xcode command line tools or Homebrew's git to see changes here.")
        }
    }

    var body: some View {
        if let git = v.state.git {
            let selected = v.state.gitSelected.flatMap { id in git.files.first { $0.id == id } }
            GeometryReader { geo in
                VStack(spacing: 10) {
                    header(git)
                    if let selected {
                        ScrollView { VStack(spacing: 10) { files(git) } }
                            .frame(height: min(max(130, geo.size.height * 0.34), listHeight(git)))
                        // Measured, not taken from the review mode: a dragged column can be as wide.
                        DiffPanel(v: v, file: selected, width: geo.size.width - 24)
                    } else {
                        ScrollView { VStack(spacing: 10) { files(git) } }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
        } else {
            let empty = Self.emptyText(v.state)
            VStack(spacing: 10) {
                if v.state.gitLook == nil && v.state.remoteHost == nil { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.triangle.branch").font(.system(size: 28, weight: .light)).foregroundStyle(v.accent) }
                Text(empty.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(v.text)
                if empty.title != empty.detail { Text(empty.detail).font(.system(size: 12)).foregroundStyle(v.secondary).multilineTextAlignment(.center) }
            }
            .padding(.vertical, 50).padding(.horizontal, 16).frame(maxWidth: .infinity)
            Spacer(minLength: 0)
        }
    }

    /// About what the file list needs, so a short list does not leave a gap above the diff.
    private func listHeight(_ git: GitStatus) -> CGFloat {
        let groups = Set(git.files.map(\.area)).count
        return CGFloat(groups) * 52 + CGFloat(git.files.count) * 34 + 10
    }

    private func header(_ git: GitStatus) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "cube").font(.system(size: 22)).foregroundStyle(v.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: (git.root as NSString).lastPathComponent).font(.system(size: 17, weight: .semibold)).foregroundStyle(v.text).lineLimit(1)
                Text(git.mainRepository.map { "Worktree of \($0)" } ?? "Current worktree").font(.system(size: 12)).foregroundStyle(v.secondary)
            }
            .help((git.root as NSString).abbreviatingWithTildeInPath + (git.upstream.map { " · upstream \($0)" } ?? " · no upstream"))
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 6) {
                    if git.ahead > 0 { Text(verbatim: "↑\(git.ahead)").font(.system(size: 11).monospacedDigit()).foregroundStyle(v.secondary).help("\(git.ahead) to push to \(git.upstream ?? "upstream")") }
                    if git.behind > 0 { Text(verbatim: "↓\(git.behind)").font(.system(size: 11).monospacedDigit()).foregroundStyle(v.warning).help("\(git.behind) to pull from \(git.upstream ?? "upstream")") }
                    v.chip("arrow.triangle.branch", git.branch ?? "detached \(git.commit ?? "")")
                        .help(git.branch == nil ? "No branch checked out." : "The branch checked out. Nothing is switched from here.")
                }
                InspectorView.changes(p, v, separator: " changed  ").font(.system(size: 12.5).monospacedDigit()).help(p.countsHelp)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func files(_ git: GitStatus) -> some View {
        if git.files.isEmpty {
            v.card(.staged, "checkmark.seal", "No changes") { v.note("Nothing to commit; the working tree is clean.") }
        }
        let groups: [(InspectorSection, String, [GitFile])] = [
            (.conflicted, "Conflicts", git.files.filter { $0.area == .conflicted }),
            (.staged, "Staged", git.files.filter { $0.area == .staged }),
            (.unstaged, "Changes", git.files.filter { $0.area == .unstaged }),
            (.untracked, "Untracked", git.files.filter { $0.area == .untracked }),
        ]
        ForEach(groups.filter { !$0.2.isEmpty }, id: \.0) { section, title, files in
            v.card(section, section == .conflicted ? "exclamationmark.triangle" : "square.stack.3d.up", "\(title) · \(files.count)") {
                VStack(spacing: 2) { ForEach(files) { fileRow($0) } }
            }
        }
        if git.totalFiles > git.files.count || git.listCut {
            v.note("Showing the first \(git.files.count) of \(git.totalFiles)\(git.listCut ? "+" : "") changes.")
        }
        if git.countsSlow {
            v.note("Line counts are skipped here: reading them took more than 5 seconds. The list stays live; open the Git tab again to retry the counts.")
        }
    }

    static func badgeColor(_ code: Character, _ v: InspectorView) -> Color {
        switch code {
        case "A", "?": v.success
        case "D", "U": v.danger
        case "R", "C": v.accent
        default: v.warning
        }
    }

    private func fileRow(_ file: GitFile) -> some View {
        let selected = v.state.gitSelected == file.id
        let name = (file.path as NSString).lastPathComponent, folder = (file.path as NSString).deletingLastPathComponent
        let letter = file.code == "?" ? "U" : String(file.code)
        let tint = Self.badgeColor(file.code, v)
        return Button { v.selectFile(selected ? nil : file) } label: {
            HStack(spacing: 9) {
                Image(systemName: "doc").font(.system(size: 13)).foregroundStyle(v.secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: name).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1).truncationMode(.middle)
                    if !folder.isEmpty { Text(verbatim: folder).font(.system(size: 10.5)).foregroundStyle(v.muted).lineLimit(1).truncationMode(.head) }
                }
                Spacer(minLength: 4)
                if let added = file.added, let removed = file.removed, added + removed > 0 {
                    (Text(verbatim: added > 0 ? "+\(added)" : "").foregroundColor(v.success) + Text(verbatim: removed > 0 ? " −\(removed)" : "").foregroundColor(v.danger))
                        .font(.system(size: 11).monospacedDigit())
                }
                Text(verbatim: letter).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(tint)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.12)))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint.opacity(0.55)))
                    .help(file.code == "?" ? "Untracked" : file.originalPath.map { "Renamed from \($0)" } ?? Self.statusName(file.code))
            }
            .padding(.horizontal, 8).frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? v.active : .clear))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? v.accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file.path)
        .contextMenu {
            Button("Copy Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(file.path, forType: .string) }
            Button("Copy Name") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(name, forType: .string) }
            if file.code != "D", let root = v.state.git?.root {
                Button("Open File Beside") { v.openFile((root as NSString).appendingPathComponent(file.path)) }
            }
        }
        .accessibilityLabel("\(name), \(file.code == "?" ? "untracked" : Self.statusName(file.code))")
    }

    static func statusName(_ code: Character) -> String {
        switch code {
        case "M": "Modified"
        case "A": "Added"
        case "D": "Deleted"
        case "R": "Renamed"
        case "C": "Copied"
        case "T": "Type changed"
        case "U": "Conflict"
        default: "Changed"
        }
    }
}

/// The newest diff parsed once, not on every redraw of the inspector, and paired for the side-by-side
/// view the first time that is shown. Not private: the self-test checks a second diff's pairs.
@MainActor enum DiffCache {
    static var text: String?
    static var parsed: (rows: [DiffRow], hunks: [Int], more: Bool) = ([], [], false)
    static var split: [SplitRow]?
    /// The widest text in the side-by-side rows, in the diff's font: of the rows with two halves,
    /// and of those across both. A lazy list does not take its width from its rows, so the view
    /// sizes its scroll content from these. Measured with the pairs, so they go with them.
    static var splitWidths: (paired: CGFloat, across: CGFloat) = (0, 0)
    /// The widest line of the unified rows, measured once per diff, for the same reason.
    static var unifiedWidth: CGFloat = 0
    static func rows(_ diff: String) -> (rows: [DiffRow], hunks: [Int], more: Bool) {
        if diff != text {
            (text, parsed, split) = (diff, DiffModel.rows(diff), nil)
            unifiedWidth = parsed.rows.reduce(0) { max($0, measure($1)) }
        }
        return parsed
    }
    /// A row's text in the diff's font, with room to spare: SwiftUI draws a line up to 0.2 pt wider
    /// than this measures it, and may lay out a tab or a glyph from a fallback font wider still
    /// (not measured), so two characters more, and a tab stop more for every tab. Too much only
    /// lets the view scroll a little past the end.
    static func measure(_ r: DiffRow?) -> CGFloat {
        r.map { row in
            let tabs = row.text.reduce(0) { $1 == "\t" ? $0 + 1 : $0 }
            return ceil((row.text as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]).width) + 16 + CGFloat(28 * tabs)
        } ?? 0
    }
    static func split(_ diff: String) -> [SplitRow] {
        let parsed = rows(diff)
        if let split { return split }
        let made = DiffModel.split(parsed.rows)
        let w = measure
        splitWidths = made.reduce((0, 0)) { m, r in r.across ? (m.paired, max(m.across, w(r.left))) : (max(m.paired, w(r.left), w(r.right)), m.across) }
        split = made
        return made
    }
}

/// One file's read-only diff: old and new line numbers, hunk by hunk; long lines scroll. Side by
/// side when the card is wide enough and the user asked for it.
private struct DiffPanel: View {
    let v: InspectorView
    let file: GitFile
    /// The card's width, measured.
    let width: CGFloat
    @State private var hunk = 0
    /// Goes up with every press, so a press at either end (same index) scrolls back to that change too.
    @State private var presses = 0
    /// The side-by-side view's horizontal scroll and visible width, as its scroll view reports them.
    /// A new scroll view reports both first thing (measured on macOS 27); `x` is also set back to 0
    /// when one appears, since a new one always starts at the left edge.
    @State private var x: CGFloat = 0
    @State private var viewport: CGFloat?

    var body: some View {
        let parsed = v.state.gitDiff.map(DiffCache.rows)
        // Hidden, not greyed out, where there is nothing to choose; the choice is kept for a wider card.
        let canSplit = parsed.map { DiffModel.fitsSplit(width) && DiffModel.splittable($0.rows) } ?? false
        let split = v.state.on("diff.split")
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc").font(.system(size: 15)).foregroundStyle(v.secondary)
                Text(verbatim: (file.path as NSString).lastPathComponent).font(.system(size: 15, weight: .semibold)).foregroundStyle(v.text)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer(minLength: 4)
                HStack(spacing: 0) {
                    iconButton("chevron.left", "Previous change") { move(-1, parsed?.hunks ?? []) }
                    v.hairline.frame(width: 1, height: 18)
                    iconButton("chevron.right", "Next change") { move(1, parsed?.hunks ?? []) }
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(v.hairline))
                if canSplit {
                    iconButton("rectangle.split.2x1", split ? "Unified view" : "Side by side", tint: split ? v.accent : nil) { v.toggle("diff.split") }
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(v.hairline))
                }
                iconButton(v.state.gitExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           v.state.gitExpanded ? "Narrower review" : "Expand review", action: v.expandReview)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(v.hairline))
                iconButton("xmark", "Close the diff") { v.selectFile(nil) }
            }
            .padding(.horizontal, 12).padding(.top, 10)
            HStack {
                Text(DiffModel.comparison(file.area)).font(.system(size: 12)).foregroundStyle(v.secondary)
                Spacer()
                v.badge("Read only", v.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            v.hairline.frame(height: 1)
            if let parsed {
                if parsed.rows.isEmpty {
                    v.note("No changes for this comparison").padding(12)
                    Spacer(minLength: 0)
                } else if canSplit && split, let diff = v.state.gitDiff {
                    splitRows(parsed, DiffCache.split(diff))
                } else {
                    rows(parsed)
                }
            } else {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Reading the diff…").font(.system(size: 12)).foregroundStyle(v.muted) }.padding(12)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(v.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(v.hairline))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        // Presses too: a new file opens at its top, where its mode or rename lines are, not at a change.
        .onChange(of: file.id) { _, _ in (hunk, presses) = (0, 0) }
    }

    private func move(_ by: Int, _ hunks: [Int]) {
        guard !hunks.isEmpty else { return }
        hunk = min(max(hunk + by, 0), hunks.count - 1)
        presses += 1
    }

    private func iconButton(_ symbol: String, _ help: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(tint ?? v.text).frame(width: 28, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    private func rows(_ parsed: (rows: [DiffRow], hunks: [Int], more: Bool)) -> some View {
        let numbered = parsed.rows.contains { $0.old != nil || $0.new != nil }
        // A lazy list is as wide as the rows it has built, so a long line further down could not be
        // scrolled to its end: the content is as wide as the widest line (numbers, marker, text and
        // the row's end space), and at least the card, so every row's fill runs across.
        let widest = (numbered ? 76 : 0) + 22 + DiffCache.unifiedWidth + 12
        let w = viewport ?? width - 2 // what the scroll view shows (less an always-shown scroller) once it says
        return ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(parsed.rows) { row in line(row, numbered: numbered).id(row.id) }
                    if parsed.more {
                        Text(verbatim: "The diff goes on; the first \(parsed.rows.count) lines are shown.").font(.system(size: 11)).foregroundStyle(v.muted).padding(8)
                    }
                }
                .frame(width: max(w, widest), alignment: .leading)
                .padding(.vertical, 4)
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, new in viewport = new > 0 ? new : nil }
            .onChange(of: presses) { _, _ in
                if parsed.hunks.indices.contains(hunk) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(parsed.hunks[hunk], anchor: .top) } }
            }
            // Back from the side-by-side view: at the change the arrows were on (not verified on screen).
            .onAppear { if presses > 0, parsed.hunks.indices.contains(hunk) { proxy.scrollTo(parsed.hunks[hunk], anchor: .top) } }
        }
    }

    /// Side by side in one lazy list that scrolls both ways: each row's halves are framed to the
    /// visible width and moved along with the horizontal scroll, so the number and marker columns
    /// stay put, while the text inside each half moves back by the same amount. One scroll moves both
    /// sides' text; two scroll views, one per side, made SwiftUI build every row at once.
    private func splitRows(_ parsed: (rows: [DiffRow], hunks: [Int], more: Bool), _ split: [SplitRow]) -> some View {
        let w = viewport ?? width - 2 // inside the card's border until the scroll view reports
        let room = max(0, (w - 1) / 2 - 60) // a half less its 38 pt numbers and 22 pt marker
        // As far as the widest text runs past its half (a half's text starts `w - room` from the
        // row's left edge, a row across both's at 60), so every line's end can be scrolled to.
        let widest = DiffCache.splitWidths
        let scrollWidth = max(w, w - room + widest.paired, 60 + widest.across)
        return ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(split) { row in
                        Group {
                            if row.across, let r = row.left {
                                cell(r, number: nil, room: max(0, w - 60))
                            } else {
                                HStack(spacing: 0) {
                                    cell(row.left, number: row.left?.old, room: room)
                                    v.hairline.frame(width: 1)
                                    cell(row.right, number: row.right?.new, room: room)
                                }
                            }
                        }
                        .frame(width: w, alignment: .leading).offset(x: x)
                        .font(.system(size: 12, design: .monospaced))
                        // At least: a line separator inside a line (U+2028) draws its text on two.
                        .frame(minHeight: 19).id(row.id)
                        .accessibilityElement(children: .ignore).accessibilityLabel(DiffModel.spoken(row))
                    }
                    if parsed.more {
                        Text(verbatim: "The diff goes on; the first \(parsed.rows.count) lines are shown.").font(.system(size: 11)).foregroundStyle(v.muted).padding(8).offset(x: x)
                    }
                }
                .frame(width: scrollWidth, alignment: .leading)
                .padding(.vertical, 4)
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.x }) { _, new in x = max(0, new) }
            // Its own visible width, so a vertical scroller that is always shown is not drawn over. A
            // scroll view made again reports 0 first, and its real width only once that changes.
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, new in viewport = new > 0 ? new : nil }
            .onChange(of: presses) { _, _ in
                if parsed.hunks.indices.contains(hunk) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(parsed.hunks[hunk], anchor: .topLeading) } }
            }
            .onAppear {
                x = 0
                // From the unified view: at the change the arrows were on (not verified on screen).
                if presses > 0, parsed.hunks.indices.contains(hunk) { proxy.scrollTo(parsed.hunks[hunk], anchor: .topLeading) }
            }
        }
    }

    /// One half of a side-by-side row (or a row across both, without numbers): its number, marker
    /// and text, in the unified view's colours. No line here is a blank in the well's tone, so it
    /// does not read as an unchanged line.
    @ViewBuilder private func cell(_ row: DiffRow?, number: Int?, room: CGFloat) -> some View {
        if let row {
            let look = look(row.kind)
            HStack(spacing: 0) {
                Text(verbatim: number.map(String.init) ?? "").frame(width: 38, alignment: .trailing)
                Text(verbatim: look.mark).frame(width: 22).foregroundStyle(look.tint)
                Text(verbatim: row.text.isEmpty ? " " : row.text).foregroundStyle(look.body).fixedSize().offset(x: -x)
                    .frame(width: room, alignment: .leading).clipped().textSelection(.enabled)
            }
            .foregroundStyle(v.muted)
            .frame(maxHeight: .infinity)
            .background(look.fill)
        } else {
            v.well.opacity(0.5).frame(width: room + 60)
        }
    }

    /// A row's marker, its colour, its fill and its text's colour, the same in both views.
    private func look(_ kind: DiffRow.Kind) -> (mark: String, tint: Color, fill: Color, body: Color) {
        let (mark, tint, fill): (String, Color, Color) = switch kind {
        case .added: ("+", v.success, v.success.opacity(0.14))
        case .removed: ("−", v.danger, v.danger.opacity(0.16))
        case .hunk: ("", v.muted, v.well)
        case .meta, .note: ("", v.muted, .clear)
        case .context: ("", v.text, .clear)
        }
        return (mark, tint, fill, kind == .added || kind == .removed || kind == .context ? v.text : tint)
    }

    private func line(_ row: DiffRow, numbered: Bool) -> some View {
        let (mark, tint, fill, body) = look(row.kind)
        return HStack(spacing: 0) {
            if numbered {
                Text(verbatim: row.old.map(String.init) ?? "").frame(width: 38, alignment: .trailing)
                Text(verbatim: row.new.map(String.init) ?? "").frame(width: 38, alignment: .trailing)
            }
            Text(verbatim: mark).frame(width: 22).foregroundStyle(tint)
            Text(verbatim: row.text.isEmpty ? " " : row.text).foregroundStyle(body).fixedSize().textSelection(.enabled)
            Spacer(minLength: 12)
        }
        .font(.system(size: 12, design: .monospaced)).foregroundStyle(v.muted)
        .frame(minHeight: 19)
        .background(fill)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.kind == .added ? "Added " : row.kind == .removed ? "Removed " : "")\(row.text)")
    }
}

// MARK: - Tools

private struct ToolsTab: View {
    let v: InspectorView
    let p: SessionPresentation
    var query: String { v.state.query.trimmingCharacters(in: .whitespaces).lowercased() }
    func matches(_ name: String) -> Bool { query.isEmpty || name.lowercased().contains(query) }

    var body: some View {
        HStack(spacing: 8) {
            v.providerIcon(p, size: 20)
            Text("Session tools").font(.system(size: 17, weight: .semibold)).foregroundStyle(v.text)
            Spacer(minLength: 6)
            v.followControl(prefix: p.provider?.rawValue)
        }
        .padding(.vertical, 2)
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(v.muted)
            TextField("Search tools, skills, plugins, or MCP servers…", text: Binding(get: { v.state.query }, set: v.setQuery))
                .textFieldStyle(.plain).font(.system(size: 13))
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8).fill(v.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(v.hairline))
        if p.provider == nil {
            v.note("No AI session in this terminal: no skills, plugins or MCP servers to show.").padding(.top, 4)
        } else if !p.transcriptRead {
            // A source that never fills tools (remote Claude has no transcript here) says so, not "yet".
            v.note(p.unsupportedNote(in: [.skills, .plugins, .mcp]) ?? "Nothing read from this session's transcript yet, so its tools are not known.").padding(.top, 4)
            // Forwarded figures still have a source and an age worth showing.
            if p.forwardedFrom != nil { DetailsCard(v: v, p: p) }
        } else {
            if p.shows(.skills) { SkillsCard(t: self) }
            if p.shows(.plugins) { PluginsCard(t: self) }
            if p.shows(.mcp) { ServersCard(t: self) }
            if let note = p.unsupportedNote(in: [.skills, .plugins, .mcp]) { v.note(note) }
            DetailsCard(v: v, p: p)
        }
    }

    /// The section's own summary, or "3 of 12" while a search filters it.
    func summary(_ shown: Int, of total: Int, _ text: String) -> String { query.isEmpty ? text : "\(shown) of \(total)" }
}

private struct SkillsCard: View {
    let t: ToolsTab
    var v: InspectorView { t.v }
    var p: SessionPresentation { t.p }

    var body: some View {
        let used = p.skills.filter { t.matches($0.name) }
        let available = p.skillsAvailable.filter(t.matches)
        let open = v.state.on("open.availableSkills") || !t.query.isEmpty
        v.card(.skills, "graduationcap", "Skills", trailing: t.summary(used.count + available.count, of: p.skills.count + p.skillsAvailable.count, p.skillsHeader)) {
            if !used.isEmpty {
                HStack { Text("Skill"); Spacer(); Text("Attributed tokens") }.font(.system(size: 12)).foregroundStyle(v.muted)
            }
            ForEach(used) { skill in
                Button { v.toggle("open.skill.\(skill.name)") } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: skill.name).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1).truncationMode(.middle)
                        v.badge("Used", v.accent)
                        Spacer(minLength: 4)
                        Text(verbatim: skill.tokens.map(InspectorFormat.tokens) ?? "Not reported").font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(skill.tokens == nil ? v.secondary : v.text)
                    }
                    .frame(minHeight: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if v.state.on("open.skill.\(skill.name)") {
                    v.note([skill.uses == 1 ? "Used once" : "Used \(skill.uses) times",
                            SessionSummary.pluginName(skill.name).map { "from the \($0) plugin" },
                            "attributed tokens are the replies made while it was in use"].compactMap { $0 }.joined(separator: " · ") + ".")
                        .padding(.leading, 8)
                }
            }
            if used.isEmpty && t.query.isEmpty { v.note("No skill used in this session yet.") }
            if !used.isEmpty { v.note("Attributed usage is part of session totals.") }
            if !p.skillsAvailable.isEmpty && t.query.isEmpty {
                Button { v.toggle("open.availableSkills") } label: {
                    HStack(spacing: 4) {
                        Text(open ? "Hide available skills" : "Show available skills")
                        Image(systemName: open ? "chevron.up" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(v.accent)
                }
                .buttonStyle(.plain)
            }
            if open {
                ForEach(available, id: \.self) { name in
                    HStack(spacing: 8) {
                        Text(verbatim: name).font(.system(size: 12.5)).foregroundStyle(v.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        v.badge("Available", v.muted)
                    }
                }
            }
        }
    }
}

private struct PluginsCard: View {
    let t: ToolsTab
    var v: InspectorView { t.v }
    var p: SessionPresentation { t.p }

    var body: some View {
        let shown = p.plugins.filter { t.matches($0.name) }
        v.card(.plugins, "powerplug", "Plugins", trailing: t.summary(shown.count, of: p.plugins.count, "\(p.plugins.count) loaded")) {
            if p.plugins.isEmpty { v.note("No plugin seen in this session.") }
            ForEach(shown) { plugin in
                let open = v.state.on("open.plugin.\(plugin.name)")
                Button { v.toggle("open.plugin.\(plugin.name)") } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "puzzlepiece.extension").font(.system(size: 14)).foregroundStyle(v.secondary).frame(width: 20)
                        Text(verbatim: plugin.name).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1)
                        Spacer(minLength: 4)
                        v.badge("Loaded", v.accent)
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(v.muted).rotationEffect(.degrees(open ? 90 : 0))
                    }
                    .frame(minHeight: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open {
                    v.note([plugin.skills == 1 ? "1 skill" : "\(plugin.skills) skills",
                            plugin.tokens.map { "\(InspectorFormat.tokens($0)) attributed tokens" },
                            "seen in the session's own lists (loaded; not proof it ran)"].compactMap { $0 }.joined(separator: " · ") + ".")
                        .padding(.leading, 30)
                }
            }
        }
    }
}

private struct ServersCard: View {
    let t: ToolsTab
    var v: InspectorView { t.v }
    var p: SessionPresentation { t.p }

    var body: some View {
        let shown = p.servers.filter { t.matches($0.name) }
        v.card(.mcp, "cube", "MCP servers", trailing: t.summary(shown.count, of: p.servers.count, "\(p.mcpConnected) connected")) {
            if p.servers.isEmpty { v.note("No MCP server seen in this session.") }
            ForEach(shown) { server in
                let open = v.state.on("open.mcp.\(server.name)")
                Button { v.toggle("open.mcp.\(server.name)") } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "cube").font(.system(size: 16)).foregroundStyle(v.secondary).frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: server.name).font(.system(size: 13)).foregroundStyle(v.text).lineLimit(1)
                            HStack(spacing: 5) {
                                Circle().fill(color(server.state)).frame(width: 7, height: 7)
                                Text(label(server.state)).font(.system(size: 11.5)).foregroundStyle(color(server.state))
                            }
                        }
                        Spacer(minLength: 4)
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            Text(verbatim: ([server.tools == 0 ? "tools not listed" : server.tools == 1 ? "1 tool" : "\(server.tools) tools"]
                                            + [server.tokens.map { "\(InspectorFormat.tokens($0)) attributed tokens" }].compactMap { $0 }
                                            + [server.lastCall.map { "last call " + InspectorFormat.age(context.date.timeIntervalSince($0)) }].compactMap { $0 }).joined(separator: " · "))
                                .font(.system(size: 12).monospacedDigit()).foregroundStyle(v.secondary).lineLimit(1)
                        }
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(v.muted).rotationEffect(.degrees(open ? 90 : 0))
                    }
                    .frame(minHeight: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                if open {
                    v.note("\(server.calls == 1 ? "1 call" : "\(server.calls) calls") this session. The state is what Claude Code's own connection reported in the transcript; a call proves recent use, not health.")
                        .padding(.leading, 32)
                }
            }
        }
    }

    private func label(_ state: MCPServerInfo.State) -> String {
        switch state { case .connected: "Connected"; case .pending: "Connecting"; case .failed: "Failed" }
    }
    private func color(_ state: MCPServerInfo.State) -> Color {
        switch state { case .connected: v.success; case .pending: v.warning; case .failed: v.danger }
    }
}

private struct DetailsCard: View {
    let v: InspectorView
    let p: SessionPresentation

    var body: some View {
        let open = v.state.on("open.usageDetails")
        VStack(alignment: .leading, spacing: 8) {
            Button { v.toggle("open.usageDetails") } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar").font(.system(size: 14)).foregroundStyle(v.secondary).frame(width: 20)
                    Text("Usage details").font(.system(size: 14, weight: .semibold)).foregroundStyle(v.text)
                    Spacer(minLength: 6)
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        Text(verbatim: p.detailsHeader(now: context.date))
                            .font(.system(size: 11.5)).foregroundStyle(v.secondary).lineLimit(1)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(v.muted).rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 12).frame(height: 40).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(p.detailNotes(statusLine: v.state.status != nil), id: \.self) { v.note($0) }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(v.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(v.hairline))
        .id(InspectorSection.usageDetails.rawValue)
    }
}

/// Hosts the inspector. Its size is the window's to decide, and it starts right under the title strip.
final class InspectorHost: NSHostingView<InspectorView> {
    required init(rootView: InspectorView) {
        super.init(rootView: rootView)
        sizingOptions = []
        safeAreaRegions = []
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Esc with the keyboard in the inspector closes one over the terminals. Only then does it
    /// answer for Esc at all, so otherwise Esc goes where it went before; `super` has no
    /// cancelOperation (NSResponder only declares it), so a call that is not taken is passed on.
    var takesEscape: () -> Bool = { false }
    var onEscape: () -> Void = {}
    override func responds(to aSelector: Selector!) -> Bool {
        aSelector == #selector(NSResponder.cancelOperation(_:)) ? takesEscape() : super.responds(to: aSelector)
    }
    override func cancelOperation(_ sender: Any?) {
        if takesEscape() { onEscape() } else { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }
}
