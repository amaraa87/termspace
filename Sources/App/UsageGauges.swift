import SwiftUI

/// One usage icon in the title bar and the footer: a plan window ("5h", "7d") or a model's weekly
/// limit ("Fable") that the inspected tab reports, drawn like the Mac's battery (a bar) or as a ring
/// (Settings › AI Tools › Plan usage).
struct UsageGauge: Equatable, Identifiable, Sendable {
    var id: String { short }
    var short: String
    /// For the tooltip and VoiceOver: "5-hour window", "Weekly", "Fable only".
    var name: String
    var percent: Int
    var resetsAt: Date?
    var tone: SessionPresentation.Tone
    /// A stored reading (Claude Code's cache, or Codex's newest request): when it was made.
    var readAt: Date?
    /// The window's last reading, shown while the inspected tab reports none.
    var kept = false
}

enum UsageGauges {
    /// The inspected tab's plan windows, and with `models` its per-model weekly limits after them
    /// (the title bar shows those; the footer keeps to the plan's windows). None from a remote
    /// session gone quiet: its forwarded figures are stale, and the footer leaves them out too.
    static func of(_ p: SessionPresentation, models: Bool = true) -> [UsageGauge] {
        guard p.forwardedState != .stale else { return [] }
        return (p.limits + (models ? p.modelLimits : [])).map { l in
            let short = l.label.hasSuffix(" limit") ? String(l.label.dropLast(6)) : l.label.hasSuffix(" only") ? String(l.label.dropLast(5)) : l.label
            let name = short == "5h" ? "5-hour window" : short == "7d" ? "Weekly" : l.label
            return UsageGauge(short: short, name: name, percent: l.percent, resetsAt: l.resetsAt, tone: SessionPresentation.limitTone(l.percent),
                              readAt: p.limitsCached ? p.limitsFetched : nil)
        }
    }

    /// The window's last reading after a refresh: the tab's own when it reports any, read on this
    /// Mac. A remote session's forwarded figures are never kept: it can go quiet, and its figures
    /// would then come back as the window's last reading in other tabs.
    static func last(after current: [UsageGauge], forwarded: Bool, last: [UsageGauge]) -> [UsageGauge] {
        forwarded || current.isEmpty ? last : current
    }

    /// What the title bar shows: the inspected tab's own, or else the window's last reading, marked
    /// as kept, each until it resets (one with no reset time is not kept: nothing would say it is over).
    static func shown(current: [UsageGauge], last: [UsageGauge], now: Date) -> [UsageGauge] {
        guard current.isEmpty else { return current }
        return last.filter { ($0.resetsAt ?? .distantPast) > now }.map { var g = $0; g.kept = true; return g }
    }

    /// Dimmed: kept from another tab, or a stored reading an hour old or more (as the footer marks it).
    static func dimmed(_ g: UsageGauge, now: Date) -> Bool {
        g.kept || g.readAt.map { now.timeIntervalSince($0) >= 3600 } == true
    }

    /// "5-hour window: 23% used, resets 14:00. Read 3m ago." for the tooltip.
    static func help(_ g: UsageGauge, now: Date) -> String {
        let resets = g.resetsAt.map { ", resets " + InspectorFormat.clock($0, now: now) } ?? ""
        var parts = ["\(g.name): \(g.percent)% used\(resets)."]
        if let read = g.readAt { parts.append("Read " + InspectorFormat.age(max(now.timeIntervalSince(read), 0)) + ".") }
        if g.kept { parts.append("The tab in view reports none; this is the window's last reading.") }
        return parts.joined(separator: " ")
    }

    static func selfCheck() -> [String] {
        var failures: [String] = []
        func expect(_ got: String, _ want: String, _ what: String) { if got != want { failures.append("\(what): \(got), want \(want)") } }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var p = SessionPresentation()
        p.limits = [.init(label: "5h limit", percent: 23, resetsAt: now + 3600), .init(label: "7d limit", percent: 91, resetsAt: now + 86_400)]
        p.modelLimits = [.init(label: "Fable only", percent: 78, resetsAt: now + 86_400)]
        let made = of(p)
        expect(made.map { "\($0.short) \($0.name) \($0.percent) \($0.tone)" }.joined(separator: ", "),
               "5h 5-hour window 23 plain, 7d Weekly 91 danger, Fable Fable only 78 warning", "named and toned as the footer")
        expect("\(made.allSatisfy { $0.readAt == nil })", "true", "a live report has no reading time")
        var quiet = p
        quiet.forwardedState = .stale
        expect("\(of(quiet).count)", "0", "a remote session gone quiet shows none")
        let earlier = of(p)
        expect("\(last(after: earlier, forwarded: true, last: []).count)", "0", "a remote session's figures are not kept")
        expect("\(last(after: [], forwarded: true, last: earlier).count)", "3", "nor do they, or a quiet one, clear this Mac's")
        expect("\(last(after: [], forwarded: false, last: earlier).count)", "3", "a tab with none keeps the last reading")
        p.limitsCached = true
        p.limitsFetched = now - 7200
        expect("\(of(p).map { dimmed($0, now: now) })", "[true, true, true]", "a stored reading two hours old is dimmed")
        let expired = UsageGauge(short: "5h", name: "5-hour window", percent: 40, resetsAt: now - 1, tone: .plain)
        let open = UsageGauge(short: "7d", name: "Weekly", percent: 50, resetsAt: now + 60, tone: .plain)
        let unknown = UsageGauge(short: "Fable", name: "Fable only", percent: 10, resetsAt: nil, tone: .plain)
        expect(shown(current: [], last: [expired, open, unknown], now: now).map { "\($0.short) kept=\($0.kept)" }.joined(separator: ", "),
               "7d kept=true", "the last reading stays until each window resets, one without a reset time does not")
        expect(shown(current: [open], last: [expired], now: now).map { "\($0.short) kept=\($0.kept)" }.joined(separator: ", "),
               "7d kept=false", "the tab's own reading wins")
        expect("\(dimmed(open, now: now))", "false", "a live reading is not dimmed")
        return failures
    }
}

/// The icons in a row: short name, then the bar or ring (and in the footer the percentage). Colour by
/// level (the footer's tones) or one colour; with one colour, a window at the warning level or above
/// still shows it in its outline.
struct UsageGaugesView: View {
    var gauges: [UsageGauge] = []
    var style = AppSettings.UsageStyle.bar
    /// nil = by level.
    var color: ThemeColor?
    var chrome = ChromeColors(AppTheme.frost.colors(dark: true))
    /// The footer's form: percentages, and no tooltip of its own (the part's says more).
    var showsPercent = false
    var now = Date()

    var body: some View {
        // Redrawn every minute, so a stored reading dims once it is an hour old though nothing else changed.
        TimelineView(.periodic(from: now, by: 60)) { context in row(now: max(context.date, now)) }
    }

    private func row(now: Date) -> some View {
        HStack(spacing: 10) {
            ForEach(gauges) { g in
                HStack(spacing: 4) {
                    Text(verbatim: g.short).font(.system(size: showsPercent ? 12.5 : 10, weight: showsPercent ? .regular : .semibold))
                        .foregroundStyle(Color(nsColor: showsPercent ? chrome.text : chrome.secondary))
                    UsageGaugeIcon(fraction: CGFloat(g.percent) / 100, style: style, fill: fill(g), outline: outline(g))
                    if showsPercent { Text(verbatim: "\(g.percent)%").font(.system(size: 12.5)).monospacedDigit().foregroundStyle(g.tone == .plain ? Color(nsColor: chrome.text) : tone(g.tone)) }
                }
                .opacity(UsageGauges.dimmed(g, now: now) ? 0.5 : 1)
                .help(showsPercent ? "" : UsageGauges.help(g, now: now))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(g.name) \(g.percent)%")
            }
        }
        .fixedSize()
    }

    private func tone(_ t: SessionPresentation.Tone) -> Color {
        switch t {
        case .danger: Color(nsColor: chrome.danger)
        case .warning: Color(nsColor: chrome.warning)
        default: Color(nsColor: chrome.success)
        }
    }
    private func fill(_ g: UsageGauge) -> Color { color.map { Color(nsColor: $0.nsColor) } ?? tone(g.tone) }
    private func outline(_ g: UsageGauge) -> Color {
        color != nil && g.tone != .plain ? tone(g.tone) : Color(nsColor: chrome.secondary).opacity(0.7)
    }
}

/// The title bar's icons: one button that opens the Session tab at its usage, so a press on it
/// never drags the window.
final class UsageGaugesHost: NSHostingView<UsageGaugesButton> {
    required init(rootView: UsageGaugesButton) {
        super.init(rootView: rootView)
        // Its own width is what the title bar makes room for (with none it would measure nothing).
        sizingOptions = [.intrinsicContentSize]
        safeAreaRegions = []
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct UsageGaugesButton: View {
    var gauges = UsageGaugesView()
    var open: () -> Void = {}
    var body: some View {
        Button(action: open) { gauges.padding(.horizontal, 4).frame(maxHeight: .infinity).contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }
}

struct UsageGaugeIcon: View {
    var fraction: CGFloat
    var style: AppSettings.UsageStyle
    var fill: Color
    var outline: Color

    var body: some View {
        let f = min(max(fraction, 0), 1)
        switch style {
        case .bar:
            // A battery: a body with the level inside, and a nub on its right.
            HStack(spacing: 1) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).strokeBorder(outline, lineWidth: 1).frame(width: 20, height: 10)
                    RoundedRectangle(cornerRadius: 1.5).fill(fill).frame(width: max(f > 0 ? 1.5 : 0, 16 * f), height: 6).padding(.leading, 2)
                }
                RoundedRectangle(cornerRadius: 1).fill(outline).frame(width: 1.5, height: 4)
            }
        case .ring:
            ZStack {
                Circle().stroke(outline.opacity(0.45), lineWidth: 2)
                Circle().trim(from: 0, to: f).stroke(fill, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: 12, height: 12)
        }
    }
}
