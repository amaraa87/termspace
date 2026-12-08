import AppKit
import SwiftUI

/// The strip along the bottom of the window, as in the owner's design: branch, provider and
/// model, activity, context, session time, MCP servers and machine, for the inspected tab (the
/// same `SessionPresentation` as the inspector, so the two always agree). Each part opens the
/// inspector where it is explained; none switches a model or a branch. Last, how many tabs want
/// attention; a click goes to one. Everything comes from signals the terminals send and the
/// session's own files; nothing is read off a screen.
@MainActor
final class StatusBarView: NSView, ChromeColored {
    struct State: Equatable {
        var presentation = SessionPresentation()
        /// Tabs anywhere that want attention.
        var attention = 0
        var chrome = ChromeColors(AppTheme.frost.colors(dark: true))
        var usageStyle = AppSettings.UsageStyle.bar
        var usageColor: ThemeColor?
    }

    var state = State() { didSet { if state != oldValue { refresh() } } }
    /// A part was clicked: the tab and section it opens.
    var onOpen: (InspectorTab, InspectorSection?) -> Void = { _, _ in }
    /// The attention count was clicked.
    var onShowAttention: () -> Void = {}

    private let host = FooterHost(rootView: FooterView())

    override init(frame: NSRect) {
        super.init(frame: frame)
        host.sizingOptions = []
        host.safeAreaRegions = []
        addSubview(host)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func applyChrome() {
        var s = state
        s.chrome = Palette.current
        state = s
    }

    override func layout() {
        super.layout()
        host.frame = bounds
    }

    /// The parts' texts, three spaces apart (what the self-test compares).
    var plain: String { state.presentation.footerText(now: Date()) }
    var attentionText: String { Self.attentionText(state.attention) }

    static func attentionText(_ count: Int) -> String {
        count <= 0 ? "" : count == 1 ? "1 needs attention" : "\(count) need attention"
    }

    private func refresh() {
        host.rootView = FooterView(state: state, open: { [weak self] in self?.onOpen($0, $1) }, showAttention: { [weak self] in self?.onShowAttention() })
    }
}

/// Hosts the clickable parts; a click on one never takes the keyboard from the terminal.
private final class FooterHost: NSHostingView<FooterView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct FooterView: View {
    var state = StatusBarView.State()
    var open: (InspectorTab, InspectorSection?) -> Void = { _, _ in }
    var showAttention: () -> Void = {}

    var c: ChromeColors { state.chrome }
    var p: SessionPresentation { state.presentation }

    var body: some View {
        HStack(spacing: 0) {
            // Narrow windows keep identity, activity and context, and put the rest in a menu.
            ViewThatFits(in: .horizontal) {
                parts(p.segments(now: Date()), overflow: [])
                let all = p.segments(now: Date())
                let kept: Set<SessionPresentation.Segment.Kind> = [.branch, .model, .activity, .context]
                parts(all.filter { kept.contains($0.kind) }, overflow: all.filter { !kept.contains($0.kind) })
                // The last resort may shrink: its texts are cut in the middle rather than run off the window.
                parts(all.filter { [.model, .activity, .context].contains($0.kind) }, overflow: all.filter { ![.model, .activity, .context].contains($0.kind) }, fixed: false)
            }
            Spacer(minLength: 8)
            if state.attention > 0 {
                Button(action: showAttention) {
                    HStack(spacing: 5) {
                        Image(systemName: "hand.raised.fill").font(.system(size: 11))
                        Text(StatusBarView.attentionText(state.attention)).font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(Color(nsColor: c.warning))
                    .padding(.horizontal, 10).frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Go to a tab that wants you")
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: c.strip))
        .overlay(alignment: .top) { Color(nsColor: c.hairline).frame(height: 1) }
    }

    @ViewBuilder private func parts(_ segments: [SessionPresentation.Segment], overflow: [SessionPresentation.Segment], fixed: Bool = true) -> some View {
        if fixed { partsRow(segments, overflow: overflow).fixedSize() } else { partsRow(segments, overflow: overflow) }
    }

    private func partsRow(_ segments: [SessionPresentation.Segment], overflow: [SessionPresentation.Segment]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.element.id) { i, segment in
                if i > 0 { divider }
                part(segment)
            }
            if !overflow.isEmpty {
                divider
                Menu {
                    ForEach(overflow) { segment in
                        Button(segment.kind == .elapsed ? (p.elapsed(now: Date()) ?? segment.text) : segment.text) { open(segment.opens, segment.section) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Color(nsColor: c.secondary))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.horizontal, 10)
                .help("More about this session")
            }
        }
    }

    private var divider: some View { Color(nsColor: c.hairline).frame(width: 1, height: 16) }

    private func color(_ tone: SessionPresentation.Tone) -> Color {
        switch tone {
        case .plain: Color(nsColor: c.text)
        case .muted: Color(nsColor: c.secondary)
        case .accent: Color(nsColor: c.accent)
        case .working: Color(nsColor: c.working)
        case .success: Color(nsColor: c.success)
        case .warning: Color(nsColor: c.warning)
        case .danger: Color(nsColor: c.danger)
        }
    }

    @ViewBuilder private func part(_ segment: SessionPresentation.Segment) -> some View {
        Button { open(segment.opens, segment.section) } label: {
            HStack(spacing: 6) {
                // The plan's windows are their own icons (Settings › AI Tools › Plan usage).
                if segment.kind != .limits {
                    Image(systemName: segment.symbol).font(.system(size: 13, weight: segment.kind == .model ? .bold : .regular))
                        .foregroundStyle(segment.kind == .model && segment.symbol == "asterisk" ? InspectorView.claude : segment.tone == .plain ? Color(nsColor: c.secondary) : color(segment.tone))
                }
                switch segment.kind {
                case .limits:
                    UsageGaugesView(gauges: UsageGauges.of(p, models: false), style: state.usageStyle, color: state.usageColor, chrome: c, showsPercent: true, now: Date())
                case .context:
                    Text("Context").foregroundStyle(Color(nsColor: c.text))
                    Text(verbatim: p.contextPercent.map { "\($0)%" } ?? "—").monospacedDigit().foregroundStyle(color(segment.tone))
                    meter.frame(width: 90)
                case .elapsed:
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(verbatim: p.elapsed(now: context.date) ?? segment.text).monospacedDigit().foregroundStyle(Color(nsColor: c.text))
                    }
                default:
                    Text(verbatim: segment.text).foregroundStyle(color(segment.tone)).lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 12).frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(segment.help)
        .accessibilityLabel(segment.kind == .elapsed ? "Session time" : segment.text) // the ticking time is read from its own text
    }

    private var meter: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(nsColor: c.hairline))
                if let fraction = p.contextFraction {
                    let tint = fraction >= 0.85 ? c.danger : fraction >= 0.7 ? c.warning : c.accent
                    Capsule().fill(Color(nsColor: tint)).frame(width: max(5, geo.size.width * min(max(fraction, 0), 1)))
                }
            }
        }
        .frame(height: 5)
    }
}
