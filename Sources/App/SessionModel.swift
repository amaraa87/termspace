import Foundation

// What the inspector (Session, Git, Tools) and the footer write about the inspected tab, worked
// out in one place from what the app read: the session's transcript (`ClaudeSessionSnapshot`),
// what its status line last said (`ClaudeStatus`) and git (`GitStatus`). Pure, so the self-test
// checks every label with the numbers of the owner's design brief. A number nobody reported is
// nil here and "—" or "Not reported" on screen, never 0.

/// The inspector's three tabs, as in the owner's design (docs/Termspace-Session-UI).
enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    case session, git, tools
    var id: String { rawValue }
    var title: String { rawValue == "git" ? "Git" : rawValue.capitalized }
    var symbol: String {
        switch self {
        case .session: "terminal"
        case .git: "arrow.triangle.branch"
        case .tools: "wrench.and.screwdriver"
        }
    }
    /// The width the tab asks for, as the window has room (the design's starting values).
    var width: Double {
        switch self {
        // UI-Layout-Spec.json: sessionWidth, gitExpandedWidth, toolsWidth.
        case .session: 392
        case .git: 568
        case .tools: 456
        }
    }
}

/// What the inspector column is showing, for its width. Each starts at the design's width and
/// keeps the one the user last dragged it to (the raw value is its key in UserDefaults).
enum InspectorWidthMode: String, CaseIterable, Sendable { case session, git, tools, review, document }

/// The inspector over the terminals (`WindowContentView.inspectorOver`): where it is drawn, and
/// the curve it slides on.
enum InspectorOverlay {
    /// In `free` (the room beside the sidebar, between the bars), at the window's edge on its side,
    /// at most two handles' widths (`gap`) short of the far side, so its own handle never lies on
    /// the sidebar's, `slide` of the way in (0 to 1). nil when it would be narrower than `minWidth`.
    static func frame(free: NSRect, asked: CGFloat, onLeft: Bool, slide: CGFloat, minWidth: CGFloat, gap: CGFloat) -> NSRect? {
        let w = min(asked, free.width - 2 * gap)
        guard w >= minWidth else { return nil }
        let out = w * (1 - min(max(slide, 0), 1))
        return NSRect(x: onLeft ? free.minX - out : free.maxX - w + out, y: free.minY, width: w, height: free.height)
    }

    /// The drawer curve, cubic-bezier(0.32, 0.72, 0, 1), at time `t` (0 to 1): quick to move,
    /// settling softly; the same both ways.
    static func drawer(_ t: Double) -> CGFloat {
        guard t > 0 else { return 0 }
        guard t < 1 else { return 1 }
        func bezier(_ u: Double, _ a: Double, _ b: Double) -> Double { 3 * a * u * (1 - u) * (1 - u) + 3 * b * u * u * (1 - u) + u * u * u }
        // x(u) rises on [0, 1], so halving finds the u where it is t; the curve's value is y(u).
        var (low, high) = (0.0, 1.0)
        for _ in 0..<32 { let u = (low + high) / 2; if bezier(u, 0.32, 0) < t { low = u } else { high = u } }
        return CGFloat(bezier((low + high) / 2, 0.72, 1))
    }

    static func selfCheck() -> [String] {
        var failures: [String] = []
        func expect(_ got: NSRect?, _ want: NSRect?, _ what: String) { if got != want { failures.append("\(what): \(got.map { "\($0)" } ?? "nil"), want \(want.map { "\($0)" } ?? "nil")") } }
        let free = NSRect(x: 0, y: 36, width: 1000, height: 600)
        expect(frame(free: free, asked: 400, onLeft: false, slide: 1, minWidth: 240, gap: 8), NSRect(x: 600, y: 36, width: 400, height: 600), "in, at the right edge")
        expect(frame(free: free, asked: 400, onLeft: false, slide: 0, minWidth: 240, gap: 8), NSRect(x: 1000, y: 36, width: 400, height: 600), "out, just past the right edge")
        expect(frame(free: free, asked: 400, onLeft: false, slide: 0.5, minWidth: 240, gap: 8), NSRect(x: 800, y: 36, width: 400, height: 600), "half way")
        expect(frame(free: free, asked: 400, onLeft: true, slide: 1, minWidth: 240, gap: 8), NSRect(x: 0, y: 36, width: 400, height: 600), "in, at the left edge")
        expect(frame(free: free, asked: 400, onLeft: true, slide: 0, minWidth: 240, gap: 8), NSRect(x: -400, y: 36, width: 400, height: 600), "out, past the left edge")
        expect(frame(free: NSRect(x: 230, y: 36, width: 500, height: 600), asked: 700, onLeft: false, slide: 1, minWidth: 240, gap: 8), NSRect(x: 246, y: 36, width: 484, height: 600), "two handles' widths short of the sidebar")
        expect(frame(free: NSRect(x: 0, y: 36, width: 255, height: 600), asked: 400, onLeft: false, slide: 1, minWidth: 240, gap: 8), nil, "no room")
        expect(frame(free: free, asked: 400, onLeft: false, slide: 3, minWidth: 240, gap: 8), NSRect(x: 600, y: 36, width: 400, height: 600), "a slide past 1 is 1")
        let curve = stride(from: 0.0, through: 1.0, by: 0.05).map(drawer)
        if drawer(0) != 0 || drawer(1) != 1 { failures.append("the curve runs from 0 to 1: \(drawer(0)) \(drawer(1))") }
        if zip(curve, curve.dropFirst()).contains(where: { $0 > $1 }) { failures.append("the curve never goes back: \(curve)") }
        // Quick to move: most of the way at a third of the time (cubic-bezier(0.32, 0.72, 0, 1) is at 0.88 there).
        if !(0.86...0.89).contains(drawer(1.0 / 3)) { failures.append("drawer(1/3) = \(drawer(1.0 / 3)), want about 0.88") }
        return failures
    }
}

/// The inspector's width per mode, and the drag on its inner edge.
enum InspectorWidth {
    /// Narrower than this the column steps aside (WindowContentView.inspectorMinWidth), so a
    /// drag stops here instead of making the column vanish under the pointer.
    static let narrowest: Double = 240

    /// An open file wins; the expanded review counts only on Git.
    static func mode(tab: InspectorTab, gitExpanded: Bool, document: Bool) -> InspectorWidthMode {
        if document { return .document }
        if tab == .git && gitExpanded { return .review }
        switch tab {
        case .session: return .session
        case .git: return .git
        case .tools: return .tools
        }
    }

    /// The design's width (UI-Layout-Spec.json): the tab's own, the expanded review, an open file.
    static func designWidth(_ m: InspectorWidthMode) -> Double {
        switch m {
        case .session: InspectorTab.session.width
        case .git: InspectorTab.git.width
        case .tools: InspectorTab.tools.width
        case .review: 760
        case .document: 640
        }
    }

    /// The remembered width, else the design's. The expanded review is never narrower than Git,
    /// so "Expand" never makes the column narrower.
    static func width(_ m: InspectorWidthMode, saved: [String: Double]) -> Double {
        let own = saved[m.rawValue] ?? designWidth(m)
        return m == .review ? max(own, width(.git, saved: saved)) : own
    }

    /// Where a drag stops on the narrow side: in the review, the Git width (below it `width`
    /// would bring the column back wider on mouse-up), else `narrowest`.
    static func dragFloor(_ m: InspectorWidthMode, saved: [String: Double]) -> Double {
        m == .review ? max(narrowest, width(.git, saved: saved)) : narrowest
    }

    /// What UserDefaults gave back: known modes only, finite numbers, at least `narrowest`.
    /// Per value, because one bad entry makes a whole-dictionary cast fail.
    static func decode(_ stored: Any?) -> [String: Double] {
        guard let dict = stored as? [String: Any] else { return [:] }
        var out: [String: Double] = [:]
        for (key, value) in dict {
            // Through NSNumber: a whole number comes back as an Int, which `as? Double` refuses.
            // A Bool is an NSNumber too (true = 1); it is no width, so it is dropped.
            guard InspectorWidthMode(rawValue: key) != nil, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { continue }
            let n = number.doubleValue
            guard n.isFinite else { continue }
            out[key] = max(n, narrowest)
        }
        return out
    }

    /// The width a drag to `x` asks for: the pointer stays on the middle of the gap. At most
    /// `room` (the terminals keep their minimum), at least `floor` (see `dragFloor`).
    static func dragged(x: Double, boundsWidth: Double, onLeft: Bool, gap: Double, room: Double, floor: Double = narrowest) -> Double {
        let w = onLeft ? x - gap / 2 : boundsWidth - x - gap / 2
        return min(max(w, floor), max(room, floor))
    }

    /// What mouse-up keeps of a drag from `start` to `asked`: the width, only when the column on
    /// screen moved. Where the window squeezes the column (the room caps both), a nudge changes only
    /// the width asked for, and keeping it would keep a width nobody saw.
    static func kept(_ asked: Double, from start: Double, room: Double) -> Double? {
        min(asked, room) == min(start, room) ? nil : asked
    }

    /// Empty = all good.
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ got: Double, _ want: Double, _ what: String) { if got != want { failed.append("\(what): \(got), want \(want)") } }
        func expect(_ got: String, _ want: String, _ what: String) { if got != want { failed.append("\(what): \"\(got)\", want \"\(want)\"") } }
        expect("\(mode(tab: .session, gitExpanded: false, document: false))", "session", "mode: a tab")
        expect("\(mode(tab: .git, gitExpanded: true, document: false))", "review", "mode: the expanded review")
        expect("\(mode(tab: .tools, gitExpanded: true, document: false))", "tools", "mode: expanded counts only on Git")
        expect("\(mode(tab: .git, gitExpanded: true, document: true))", "document", "mode: an open file wins")
        expect(InspectorWidthMode.allCases.map { "\(Int(width($0, saved: [:])))" }.joined(separator: " "), "392 568 456 760 640", "the design's widths")
        expect(width(.session, saved: ["session": 500]), 500, "a remembered width")
        expect(width(.git, saved: ["session": 500]), 568, "another tab's width is untouched")
        expect(width(.review, saved: ["git": 900]), 900, "expand never narrows")
        expect(width(.review, saved: ["git": 600, "review": 700]), 700, "the review's own width")
        func shown(_ d: [String: Double]) -> String { d.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") }
        expect(shown(decode(["session": 452.0, "git": 600.5, "bogus": "x"] as [String: Any])), "git=600.5 session=452.0", "decode: one bad entry drops only itself")
        expect(shown(decode(["session": 452 as Int])), "session=452.0", "decode: a whole number")
        expect(shown(decode(["tools": 100.0])), "tools=240.0", "decode: never below the step-aside width")
        expect(shown(decode(["nope": 500.0])), "", "decode: an unknown mode")
        expect(shown(decode(["git": Double.nan])), "", "decode: not a number")
        expect(shown(decode(["git": "500"])), "", "decode: a string")
        expect(shown(decode(nil)), "", "decode: nothing stored")
        expect(shown(decode("garbage")), "", "decode: not a dictionary")
        expect(shown(decode(["session": true, "tools": false, "git": 600.0] as [String: Any])), "git=600.0", "decode: a Bool is no width")
        expect(dragged(x: 1000, boundsWidth: 1600, onLeft: false, gap: 8, room: 900), 596, "drag on the right")
        expect(dragged(x: 500, boundsWidth: 1600, onLeft: true, gap: 8, room: 900), 496, "drag on the left")
        expect(dragged(x: 100, boundsWidth: 1600, onLeft: false, gap: 8, room: 900), 900, "a drag stops where the terminals keep their minimum")
        expect(dragged(x: 1500, boundsWidth: 1600, onLeft: false, gap: 8, room: 900), 240, "a drag stops before the column steps aside")
        expect(dragged(x: 1000, boundsWidth: 1600, onLeft: false, gap: 8, room: 200), 240, "no room: still never below the step-aside width")
        // Git at 900: a review drag asking 700 stops at 900, or mouse-up would snap it back wider.
        expect(dragged(x: 896, boundsWidth: 1600, onLeft: false, gap: 8, room: 1200, floor: dragFloor(.review, saved: ["git": 900])), 900,
               "a review drag below the Git width stops at the Git width")
        expect(dragFloor(.session, saved: ["git": 900]), 240, "only the review has the Git floor")
        func k(_ v: Double?) -> String { v.map { "\(Int($0))" } ?? "nil" }
        expect(k(kept(452, from: 392, room: 720)), "452", "mouse-up keeps a width that moved the column")
        expect(k(kept(392, from: 392, room: 720)), "nil", "a plain click keeps nothing")
        expect(k(kept(720, from: 760, room: 720)), "nil", "squeezed: a nudge that only changes the width asked for keeps nothing")
        expect(k(kept(600, from: 760, room: 720)), "600", "squeezed, dragged narrower than the room: kept")
        // Room 500 below the review's Git floor of 568: every drag asks 568 and nothing moves.
        expect(k(kept(568, from: 760, room: 500)), "nil", "no room for the review's floor: nothing kept")
        // A sequence, as the app keeps it: drag Session, look at Git, come back, drag Git wider
        // than the review, expand, reset Git, then what UserDefaults would give back.
        var saved: [String: Double] = [:]
        saved["session"] = dragged(x: 1116, boundsWidth: 1600, onLeft: false, gap: 8, room: 900)
        expect([width(.session, saved: saved), width(.git, saved: saved), width(.review, saved: saved)].map { "\(Int($0))" }.joined(separator: " "), "480 568 760",
               "after a Session drag: Session kept, Git and the review untouched")
        saved["git"] = 900
        expect(width(.review, saved: saved), 900, "Git dragged wider than the review: expanding keeps it")
        saved["git"] = nil
        expect([width(.session, saved: saved), width(.git, saved: saved), width(.review, saved: saved)].map { "\(Int($0))" }.joined(separator: " "), "480 568 760",
               "Git reset: the design's Git and review again, Session still kept")
        expect(shown(decode(saved as NSDictionary)), shown(saved), "what is saved reads back the same")
        return failed
    }
}

/// The parts of the inspector that fold away, and that the footer and the summary rows jump to.
enum InspectorSection: String, CaseIterable, Sendable {
    case usage, steps, subagents, changes, integrations
    case staged, unstaged, untracked, conflicted
    case skills, plugins, mcp, usageDetails
}

/// Numbers, names and times as the inspector and footer write them.
enum InspectorFormat {
    /// 980, 12.3k, 128.6k, 1.24M, 3.6B: one decimal in thousands, as the design writes them.
    static func tokens(_ n: Int) -> String {
        let v = Double(n)
        // Each step starts where the one below would round up to its next unit ("1000k").
        switch abs(v) {
        case ..<999.5: return "\(n)"
        case ..<999_950: return trim(String(format: "%.1fk", v / 1000))
        case ..<99_995_000: return trim(String(format: "%.2fM", v / 1_000_000))
        case ..<999_500_000: return String(format: "%.0fM", v / 1_000_000)
        default: return trim(String(format: "%.1fB", v / 1_000_000_000))
        }
    }
    private static func trim(_ s: String) -> String {
        guard let unit = s.last, s.contains(".") else { return s }
        var digits = String(s.dropLast())
        while digits.hasSuffix("0") { digits.removeLast() }
        if digits.hasSuffix(".") { digits.removeLast() }
        return digits + String(unit)
    }

    /// "claude-opus-5-5[1m]" → "Opus 5.5", "claude-3-5-sonnet-20241022" → "Sonnet 3.5" (older ids
    /// put the version first); a name not in either form comes back as it is.
    static func model(_ id: String?) -> String? {
        guard var id, !id.isEmpty else { return nil }
        if let bracket = id.firstIndex(of: "[") { id = String(id[..<bracket]) }
        guard id.hasPrefix("claude-") else { return id }
        let parts = id.dropFirst(7).split(separator: "-")
        // A date ("20251001") and "latest" are not part of the name or the version.
        let version = parts.filter { $0.count < 4 && $0.allSatisfy(\.isNumber) }
        guard let family = parts.first(where: { !$0.allSatisfy(\.isNumber) && $0 != "latest" }) else { return id }
        return ([family.prefix(1).uppercased() + family.dropFirst()] + (version.isEmpty ? [] : [version.joined(separator: ".")])).joined(separator: " ")
    }

    /// 45s, 12m 48s, 1h 12m; "—" for a time that is not a number (Int of infinity would stop the app).
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "—" }
        let s = Int(min(max(seconds, 0), 1e12))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    /// How long ago: "now", "40s ago", "2m ago", "3h ago", "2d ago".
    static func age(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "—" }
        let s = Int(min(max(seconds, 0), 1e12))
        if s < 2 { return "now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86_400 { return "\(s / 3600)h ago" }
        return "\(s / 86_400)d ago"
    }

    /// Rounded down, as Claude Code's own status lines do, so the two never disagree.
    static func percent(_ fraction: Double) -> Int { Int((min(max(fraction, 0), 1) * 100).rounded(.down)) }

    /// A reset time in the Mac's own time zone: "14:00" today, "Mon 14:00" within a week, else "16 Nov".
    static func clock(_ date: Date, now: Date, zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : date.timeIntervalSince(now) < 6 * 86_400 ? "EEE HH:mm" : "d MMM"
        return f.string(from: date)
    }

    /// The times Claude Code writes in its transcript ("2026-11-12T01:15:00.123Z").
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }

    /// "Apple M4 Pro" → "Mac M4 Pro"; any other chip name as the system gives it.
    static let machine: String = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return Host.current().localizedName ?? "This Mac" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "This Mac" }
        let brand = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return brand.hasPrefix("Apple ") ? "Mac " + brand.dropFirst(6) : brand
    }()
}

/// Which AI tool runs in the inspected tab. Each says only what its own source reports.
enum AIProvider: String, Equatable, Sendable {
    case claudeCode = "Claude Code", codex = "Codex", gemini = "Gemini CLI"
    /// The status bar's short name.
    var short: String { self == .claudeCode ? "Claude" : self == .codex ? "Codex" : "Gemini" }
}

/// The brief's availability labels (§11): null, unavailable and zero are different things.
enum Availability: String, Equatable, Sendable { case available, notReported, unsupported, disabled, redacted, disconnected, stale }

/// Where the inspected session's figures come from, and what that source never fills.
struct SessionSource: Equatable, Sendable {
    /// Details' "Source: …": "session transcript", "Claude Code's status line", "Claude Code on atlas (forwarded)".
    var label: String
    /// Sections this source cannot fill: hidden, with `unsupportedNote` shown once instead (not "0").
    var unsupported: Set<InspectorSection> = []
    var unsupportedNote: String?
}

/// What the inspected tab has besides a local Claude transcript and status document: a Codex, a remote frame.
/// Each data step adds its own field here, and nothing to `make`'s parameter list.
struct SessionExtras: Equatable, Sendable {
    /// The Codex in front of the tab (looked for only where no Claude Code session is found).
    var codex: CodexSnapshot?
    /// What the Termspace plugin on a remote machine last forwarded in this tab's terminal stream
    /// (`ClaudeStatus.frame(title:)`). The local status document stays `make`'s `status`; `make` ranks the two.
    var remoteStatus: ClaudeStatus?
    /// The host it came from: a remote tab's, or "remote host" when the app does not know it (an ssh typed by hand).
    var remoteHost: String?
    /// When it arrived, by this Mac's clock.
    var remoteAt: Date?
    /// Claude Code's own OpenTelemetry counters for the transcript's session (Telemetry.swift), and
    /// what to say about them; the state is nil while Settings has telemetry off.
    var telemetry: TelemetryUsage?
    var telemetryState: TelemetryState?
}

/// What the inspector and footer write about the inspected tab.
struct SessionPresentation: Equatable {
    enum Tone: Equatable { case plain, muted, accent, working, success, warning, danger }

    // Who is inspected
    /// The AI tool in the tab: Claude Code (its transcript or its status line says so) or Codex (its
    /// session file, or its program); nil = a plain terminal.
    var provider: AIProvider?
    /// Where the figures come from; nil for a plain terminal.
    var source: SessionSource?
    var title = "Terminal"
    /// "Opus 5.5 xhigh".
    var model: String?
    /// "ultracode", "advisor Fable 5.2".
    var modelExtras: [String] = []
    /// Where the tab runs: this Mac's chip, or the remote host.
    var machine = InspectorFormat.machine
    var remote = false
    /// The figures were forwarded from Claude Code on this host (a remote status frame), not read on this Mac.
    var forwardedFrom: String?
    /// `.stale` when no frame came for `remoteStaleAfter` during a turn, or `remoteIdleStaleAfter`
    /// otherwise: the footer leaves them out, the inspector keeps them, labelled (`staleNote`). A new
    /// frame makes them current again.
    var forwardedState = Availability.available
    /// The tab's folder, "~/project" (a plain terminal's footer shows it).
    var folder: String?

    // What it does
    var activity: String?
    var activityTone = Tone.muted
    /// A tool call is under way (the footer turns its symbol).
    var activityBusy = false

    // Usage
    var contextPercent: Int?
    var contextFraction: Double?
    var contextUsed: Int?
    var contextSize: Int?
    struct Limit: Equatable, Identifiable {
        var id: String { label }
        /// "5h limit", "7d limit".
        var label: String
        var percent: Int
        var resetsAt: Date?
    }
    var limits: [Limit] = []
    /// The weekly limits per model ("Fable only"), from Claude Code's cache only, shown beside
    /// `limits` (the footer keeps to the plan's windows).
    var modelLimits: [Limit] = []
    enum LimitsNote: Equatable { case shown, needsSetup, reset, notReported }
    var limitsNote = LimitsNote.notReported
    /// The windows shown are a stored reading, not a live report: Claude Code's own cache (its status
    /// line reports none here), or Codex's newest request.
    var limitsCached = false
    /// When that reading was made.
    var limitsFetched: Date?
    /// The main conversation alone (no subagents, no advisor): cumulative, every reply counted once.
    var mainTokens: TokenUsage?
    var subagentTokens = TokenUsage()
    var advisorTokens = TokenUsage()
    /// Everything the session spent: main, its advisor calls, and every subagent with theirs
    /// (the "Include subagents" total; each part counted once).
    var allTokens: TokenUsage?
    /// What fills the context window, as far as the source can say (the Usage card's coloured bar).
    var contextSplit: ContextSplit?
    /// The status line's estimate.
    var cost: Double?
    /// Codex's own token counts (input includes the cached part, so they are not a `TokenUsage`); nil = not reported.
    var codexTokens: CodexTokens?
    /// Claude Code's OpenTelemetry counters, shown beside the transcript's figures above and never
    /// added to them; only for a local Claude Code session whose transcript is read (its id joins them).
    var telemetry: TelemetryUsage?
    var telemetryState: TelemetryState?

    // Steps: only a plan the session reported (Claude's task list), never one guessed from tool calls.
    struct Step: Equatable, Identifiable {
        let id: String
        var title: String
        var state: SessionTask.Status
    }
    var plan: [Step] = []
    /// The newest tool calls, newest first (shown when there is no plan).
    var recent: [SessionStep] = []

    struct Agent: Equatable, Identifiable {
        let id: String
        var name: String
        var task: String
        var model: String?
        var running: Bool
        /// Claude Code wrote that it ended.
        var finished = false
        /// A foreground agent whose transcript stopped by the newest interrupt, or a workflow's
        /// agent that had not returned when its run ended.
        var stopped = false
        /// A workflow's agent that ended with an error.
        var failed = false
        /// One of a workflow's agents (its task names the run), not one the session started itself.
        var inWorkflow = false
        /// Unfinished and not written for this long (3 minutes or more): what it does is not known.
        var quietFor: TimeInterval?
        var tokens: Int
        var started: Date?
    }
    var agents: [Agent] = []

    // Changes
    var gitKnown = false
    var branch: String?
    /// Detached: the commit checked out.
    var commit: String?
    var uniqueFiles = 0
    /// More files changed than were listed.
    var filesCut = false
    var added = 0, removed = 0
    /// Some file has line counts (else no "+0 −0" is shown).
    var countsKnown = false
    /// A tracked file has none (binary, or counting was too slow): the sums are a part.
    var countsPartial = false

    // Tools
    struct Skill: Equatable, Identifiable {
        var id: String { name }
        var name: String
        var uses: Int
        /// The tokens of the replies the skill was in use for; nil = not reported.
        var tokens: Int?
    }
    var skills: [Skill] = []
    var skillsAvailable: [String] = []
    struct Plugin: Equatable, Identifiable {
        var id: String { name }
        var name: String
        var skills: Int
        var tokens: Int?
    }
    var plugins: [Plugin] = []
    struct Server: Equatable, Identifiable {
        var id: String { name }
        var name: String
        var state: MCPServerInfo.State
        var tools: Int
        var calls: Int
        var lastCall: Date?
        /// The replies made for it (the transcript's attribution); nil = none reported.
        var tokens: Int?
    }
    var servers: [Server] = []

    /// The session's own files were read (else only its status line is known: counts are "—").
    var transcriptRead = false
    /// Why nothing of the session is shown yet, where the general "nothing read" would not say
    /// (a Codex with no session file yet, or several).
    var sessionNote: String?
    /// When the source last changed (the Tools tab's "Updated 2s ago"): the transcript, Codex's session
    /// file, or when a remote frame arrived.
    var updated: Date?
    /// Since the Claude Code (or Codex) process started; else the status line's session duration.
    var started: Date?
    var reportedDuration: Double?

    // MARK: Texts

    /// "37% · 74k / 200k", "37%", "74k", "—".
    var contextText: String {
        switch (contextPercent, contextUsed, contextSize) {
        case let (p?, used?, size?): "\(p)% · \(InspectorFormat.tokens(used)) / \(InspectorFormat.tokens(size))"
        case let (p?, _, _): "\(p)%"
        case let (nil, used?, _): InspectorFormat.tokens(used)
        default: "—"
        }
    }
    /// Under the Usage card's bar: "74k of 200k tokens"; a window whose size is not reported has no free space to show.
    var contextCaption: String {
        switch (contextUsed, contextSize, contextPercent) {
        case let (used?, size?, _): "\(InspectorFormat.tokens(used)) of \(InspectorFormat.tokens(size)) tokens"
        case let (used?, nil, _): "\(InspectorFormat.tokens(used)) tokens; the window's size is not reported"
        case (nil, _, _?): "A percentage only: no token counts are reported."
        default: "Not reported yet (it comes with the first reply)."
        }
    }
    var planSummary: String? {
        plan.isEmpty ? nil : "\(plan.filter { $0.state == .completed }.count) of \(plan.count) complete"
    }
    var agentsSummary: String {
        let running = agents.filter(\.running).count
        return running == 0 ? "\(agents.count)" : "\(running) running · \(agents.count)"
    }
    /// "4 files · +126 −24"; "4 files" without counts; a "+" after partial sums.
    var changesText: String {
        let files = uniqueFiles == 1 ? "1 file" : "\(uniqueFiles)\(filesCut ? "+" : "") files"
        if uniqueFiles == 0 { return "No changes" }
        return countsKnown ? "\(files) · +\(added) −\(removed)\(countsPartial ? "+" : "")" : files
    }
    var countsHelp: String {
        "Lines added and removed in tracked files" + (countsPartial ? "; some files are not counted (binary, or counting took too long)" : "")
            + ". New, untracked files are not counted."
    }
    var mcpConnected: Int { servers.filter { $0.state == .connected }.count }
    var skillsText: String { transcriptRead ? "\(skills.count) used" : "—" }
    var pluginsText: String { transcriptRead ? "\(plugins.count) loaded" : "—" }
    var mcpText: String { transcriptRead ? "\(mcpConnected) connected" : "—" }
    var skillsHeader: String { "\(skills.count) used · \(skills.count + skillsAvailable.count) available" }

    /// "12m 48s" at `now`.
    func elapsed(now: Date) -> String? {
        if let started { return InspectorFormat.duration(now.timeIntervalSince(started)) }
        return reportedDuration.map { InspectorFormat.duration($0 / 1000) }
    }
    /// The inspector shows `section` (its source can fill it).
    func shows(_ section: InspectorSection) -> Bool { !(source?.unsupported.contains(section) ?? false) }
    /// The source's note for a tab whose `sections` it hides some of; nil when that tab hides nothing.
    func unsupportedNote(in sections: [InspectorSection]) -> String? { sections.allSatisfy(shows) ? nil : source?.unsupportedNote }
    /// What no source reads yet, for Details' note. Each data step deletes its own item here.
    var notYetRead: [String] { ["other AI tools"] }
    /// Details' "Source: …": the transcript's, and "· telemetry" while Claude Code's counters report beside it.
    var sourceText: String? { source.map { $0.label + (telemetry != nil ? " · telemetry" : "") } }
    /// Details' header line. "Updated" is the transcript's; telemetry's own age (its newest point's
    /// end) follows it, because the two stop at different times: "… · Updated now (telemetry 3m ago)".
    func detailsHeader(now: Date) -> String {
        [sourceText.map { "Source: " + $0 }, updated.map { "Updated " + InspectorFormat.age(now.timeIntervalSince($0)) }].compactMap { $0 }.joined(separator: " · ")
            + (telemetry?.updated.map { " (telemetry " + InspectorFormat.age(now.timeIntervalSince($0)) + ")" } ?? "")
    }

    /// The telemetry block's first line, "Telemetry since 14:02 · 38.5k"; nil unless it has figures.
    func telemetryHeadline(now: Date, zone: TimeZone = .current) -> String? {
        guard let t = telemetry else { return nil }
        return "Telemetry since " + (t.since.map { InspectorFormat.clock($0, now: now, zone: zone) } ?? "—") + " · " + InspectorFormat.tokens(t.total.total)
    }
    /// What the block says instead of figures; nil when there are figures, or telemetry is off.
    var telemetryNote: String? {
        switch telemetryState?.availability {
        case .notReported: "Telemetry: nothing received from this session yet. Claude Code sends its counters within seconds of a request; if none come, it was started before telemetry was switched on, or its own settings send them elsewhere."
        case .disabled: telemetryState?.place.map { telemetryState?.unchecked == true ? "Telemetry: left alone. \($0) could not be read to check whether it sets up Claude Code telemetry."
                                                                                   : "Telemetry: left alone. Claude Code telemetry is already set up in \($0)." }
        case .disconnected: "Telemetry: the local receiver could not start."
        default: nil
        }
    }
    struct TelemetryRow: Equatable, Identifiable {
        var id: String { title }
        var title: String
        var value: String
        /// A subagent type, under the Subagents row.
        var indented = false
    }
    /// Main, Subagents, Auxiliary (then any other source as sent), each with its cost; then each
    /// subagent type; then the cost in all.
    var telemetryRows: [TelemetryRow] {
        guard let t = telemetry else { return [] }
        let names = ["main": "Main", "subagent": "Subagents", "auxiliary": "Auxiliary", "": "Not named"]
        let order = ["main", "subagent", "auxiliary"]
        let sources = Set(t.bySource.keys).union(t.costBySource.keys).sorted { (order.firstIndex(of: $0) ?? 9, $0) < (order.firstIndex(of: $1) ?? 9, $1) }
        func money(_ d: Double) -> String { String(format: "$%.2f", d) }
        return sources.map { k in TelemetryRow(title: names[k] ?? k, value: [t.bySource[k].map { InspectorFormat.tokens($0.total) }, t.costBySource[k].map(money)].compactMap { $0 }.joined(separator: " · ")) }
            + t.byAgent.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { TelemetryRow(title: $0.key, value: InspectorFormat.tokens($0.value), indented: true) }
            + [TelemetryRow(title: "Cost", value: money(t.cost))]
    }
    /// Details' line of what telemetry attributed, hidden names as hidden: "Hidden skill (third-party) 40.4k · …".
    var telemetryBuckets: String? {
        guard let t = telemetry else { return nil }
        let kinds: [(String, [String: Int])] = [("skill", t.bySkill), ("plugin", t.byPlugin), ("MCP server", t.byServer), ("agent", t.byAgent)]
        let parts = kinds.flatMap { kind, counts in
            counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { name, n in
                (TelemetryUsage.redacted.contains(name) ? "Hidden \(kind) (\(name))" : "\(kind.prefix(1).uppercased() + kind.dropFirst()) \(name)") + " " + InspectorFormat.tokens(n)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    var elapsedHelp: String {
        started != nil ? "Time since this \(provider?.rawValue ?? "tool") process started (wall clock, idle time included)."
                       : "Claude Code's own session duration, as its status line last reported it."
    }
    /// Where the context figure comes from (the Usage card's detail). `statusLine`: Claude Code's reports one for this tab.
    func contextSource(statusLine: Bool) -> String {
        if let host = forwardedFrom { return "Percentage from Claude Code's status line on \(host), forwarded by the Termspace plugin there." }
        return provider == .codex ? "Percentage as Codex computes it: the newest reply, less the 12k tokens that are always there."
            : statusLine ? "Percentage from Claude Code's status line." : "From the newest reply in the transcript."
    }
    /// The Usage card's line where no plan window is shown; `offersSetup`: Claude Code's status line step would bring them.
    var limitsGap: (text: String, offersSetup: Bool)? {
        switch limitsNote {
        case .shown: nil
        case .needsSetup: provider == .claudeCode ? ("Plan limits come from Claude Code's status line.", true) : ("This session reports no plan limits.", false)
        case .reset: ("The plan window has just reset. \(provider?.rawValue ?? "The tool") reports the new figures with its next reply.", false)
        case .notReported: ("This session reports no plan limits (an API key, or before the first reply).", false)
        }
    }

    // MARK: Building it

    /// A Claude Code killed (or cut off) on the server sends no end frame, and in a remote tab ssh
    /// stays the running command, so no prompt or command end clears its status here. The plugin
    /// sends a frame at every turn's start and end, when Claude Code waits, and after a tool call
    /// (at most once a minute), so half an hour with none during a turn means its figures may be of
    /// a session that is gone. An idle session sends none while it is alive, so it gets longer.
    static let remoteStaleAfter: TimeInterval = 30 * 60
    // ponytail: a fixed bound for an idle session (killed while idle, it sends nothing); a periodic
    // frame from the plugin would tell alive from gone instead.
    static let remoteIdleStaleAfter: TimeInterval = 4 * 3600

    /// From what the app knows about the inspected tab. `now` decides which plan windows are still open.
    /// `extras` carries the sources besides a local Claude session (see `SessionExtras`).
    static func make(snapshot: ClaudeSessionSnapshot?, status: ClaudeStatus?, git: GitStatus?, waiting: Bool, working: Bool,
                     folder: String? = nil, remoteHost: String? = nil, tabTitle: String? = nil, extras: SessionExtras = .init(), now: Date) -> SessionPresentation {
        var p = SessionPresentation()
        p.folder = folder
        if let remoteHost { p.machine = remoteHost; p.remote = true }
        if let git {
            p.gitKnown = true
            p.branch = git.branch
            p.commit = git.branch == nil ? git.commit : nil
            p.uniqueFiles = Set(git.files.map(\.path)).count
            p.filesCut = git.totalFiles > git.files.count || git.listCut
            p.added = git.files.reduce(0) { $0 + ($1.added ?? 0) }
            p.removed = git.files.reduce(0) { $0 + ($1.removed ?? 0) }
            p.countsKnown = git.files.contains { $0.added != nil }
            // New files are never counted; a tracked one without counts is binary, or counting was too slow.
            p.countsPartial = git.countsSlow || p.filesCut || git.files.contains { $0.area != .untracked && $0.added == nil }
        }
        // Which source speaks for the tab is decided here and only here (the app only fills the
        // inputs). Between different tools or sources the top one wins: 1. a local Claude transcript;
        // 2. Codex with a proven session file; 3. a local Claude status document; 4. a remote
        // title-frame status (in-band, so below anything proven locally); 5. Codex with no file yet,
        // or ambiguous; 6. a tool only detected (Gemini); 7. a plain terminal. Rules 1 and 3 are one
        // Claude source, merged field by field below (the status line's name and model come first).
        // Rule 6 has no source yet.
        // A remote frame speaks only where nothing local does, and then as the whole status document,
        // never merged with a local one: any program can print one, while a local transcript or
        // status document is proven to be this tab's own.
        let forwarded = snapshot == nil && status == nil ? extras.remoteStatus : nil
        // Codex with a session file beats a Claude status document alone: one can outlive Claude
        // where the shell reports no end of the command, and must not put Claude's figures over a
        // proven Codex. Not where a Claude Code runs in the same job: that Codex is its plugin's
        // child, and the status document is that Claude Code's (whose transcript was not found).
        // A Codex without a file (starting, several, a subagent's, unreadable) is below it, and below a frame.
        if snapshot == nil, let codex = extras.codex, (codex.ref.rollout != nil && !codex.ref.besideClaude) || (status == nil && forwarded == nil) {
            p.fill(codex: codex, waiting: waiting, working: working, now: now)
            // Codex's file has no parts of its context: one used share and the free space.
            p.contextSplit = .make(used: p.contextUsed, size: p.contextSize, fraction: p.contextFraction)
            return p
        }
        let status = status ?? forwarded
        guard snapshot != nil || status != nil else {
            p.title = tabTitle ?? "Terminal"
            return p
        }
        let s = snapshot?.summary
        p.provider = .claudeCode
        p.source = SessionSource(label: snapshot != nil ? "session transcript" : "Claude Code's status line")
        if forwarded != nil {
            // The transcript stays on the remote machine: only the status line's figures travel.
            let host = extras.remoteHost ?? "remote host"
            // The figures are that machine's, and so is the tab while they speak: an ssh typed by
            // hand in a local tab must not show this Mac's chip, folder or branch beside them.
            p = SessionPresentation()
            (p.provider, p.machine, p.remote, p.forwardedFrom) = (.claudeCode, host, true, host)
            p.source = SessionSource(label: "Claude Code on \(host) (forwarded)", unsupported: [.steps, .subagents, .integrations, .skills, .plugins, .mcp],
                                     unsupportedNote: "Forwarded from Claude Code on \(host) by the Termspace plugin there: model, context, cost and plan limits. "
                                        + "Its steps, subagents, tokens, skills, plugins and MCP servers stay in its transcript there.")
            p.updated = extras.remoteAt
            // During a turn the plugin sends a frame after each tool call (at most once a minute); an
            // idle session, or one with a notification not yet seen, runs none, so it waits longer.
            if let at = extras.remoteAt, now.timeIntervalSince(at) > (working && !waiting ? remoteStaleAfter : remoteIdleStaleAfter) { p.forwardedState = .stale }
        }
        // Telemetry is joined by the transcript's session id: without a transcript there is none to say anything about.
        if forwarded == nil, snapshot != nil { (p.telemetry, p.telemetryState) = (extras.telemetryState?.availability == .available ? extras.telemetry : nil, extras.telemetryState) }
        p.title = status?.sessionName ?? snapshot?.ref.name ?? s?.title ?? "Claude Code"
        p.model = [status?.model.flatMap { $0.isEmpty ? nil : $0 } ?? InspectorFormat.model(s?.model), s?.effort].compactMap { $0 }.joined(separator: " ")
        if p.model?.isEmpty == true { p.model = nil }
        if s?.ultracode == true { p.modelExtras.append("ultracode") }
        if let advisor = InspectorFormat.model(s?.advisorModel) { p.modelExtras.append("advisor \(advisor)") }

        // Activity: what the session says, never read off the screen.
        let busy = working || snapshot?.ref.state == "busy"
        if waiting {
            (p.activity, p.activityTone) = ("Waiting for input", .warning)
        } else if busy, let running = s?.steps.last(where: { $0.state == .running }) {
            // "Bash  Run tests" → "Run tests": what the call is for, without its tool.
            let detail = running.title.range(of: "  ").map { String(running.title[$0.upperBound...]) } ?? running.title
            (p.activity, p.activityTone, p.activityBusy) = (detail.isEmpty ? running.tool : detail, .accent, true)
        } else if busy {
            (p.activity, p.activityTone, p.activityBusy) = ("Working", .working, true)
        } else {
            (p.activity, p.activityTone) = ("Idle", .muted)
        }

        // Context: the status line's own percentage first; tokens from the newest reply.
        p.contextSize = status?.contextWindowSize.flatMap { $0 > 0 ? $0 : nil }
        p.contextUsed = s?.contextTokens
        // The percentage from the reported number itself (29 / 100 * 100 is 28.999…, not 29).
        if let used = status?.contextUsedPercent, used.isFinite {
            let clamped = min(max(used, 0), 100)
            (p.contextFraction, p.contextPercent) = (clamped / 100, Int(clamped.rounded(.down)))
        } else if let used = p.contextUsed, let size = p.contextSize {
            (p.contextFraction, p.contextPercent) = (min(Double(used) / Double(size), 1), min(used * 100 / size, 100))
        }
        if p.contextUsed == nil, let fraction = p.contextFraction, let size = p.contextSize { p.contextUsed = Int(fraction * Double(size)) }

        // Plan windows: one whose reset time has passed is over (Claude Code drops it too).
        // The status line's figures are this session's own. Only where no status line reports at
        // all (the setup step not done) is what Claude Code last fetched for its own /usage screen
        // shown instead: a status line that reports no windows is a session without a plan (an API key).
        let reported = status?.limits ?? []
        let cached = status == nil ? snapshot?.cachedLimits : nil
        let open = (cached?.limits ?? reported).filter { ($0.resetsAt ?? .distantFuture) > now }
        p.limits = open.map { Limit(label: limitLabel($0.name), percent: Int(min(max($0.usedPercent, 0), 100).rounded(.down)), resetsAt: $0.resetsAt) }
        p.limitsNote = !open.isEmpty ? .shown : status == nil ? .needsSetup : reported.isEmpty ? .notReported : .reset
        (p.limitsCached, p.limitsFetched) = cached != nil && !open.isEmpty ? (true, cached?.fetched) : (false, nil)
        if p.limitsCached {
            p.modelLimits = (cached?.scoped ?? []).filter { ($0.resetsAt ?? .distantFuture) > now }
                .map { Limit(label: $0.name + " only", percent: Int(min(max($0.usedPercent, 0), 100).rounded(.down)), resetsAt: $0.resetsAt) }
        }
        p.cost = status?.costUSD

        if let snapshot, let s {
            // A row was read (every row carries a time): an empty or unreadable transcript is not "0 used".
            p.transcriptRead = s.lastEvent != nil
            // No reply read (none yet, or the transcript unreadable): not reported, not zero.
            p.mainTokens = s.byModel.isEmpty ? nil : s.mainUsage
            p.advisorTokens = s.advisor
            p.subagentTokens = snapshot.subagentUsage.values.reduce(TokenUsage(), +)
            p.allTokens = snapshot.sessionUsage
            p.plan = s.tasks.map { Step(id: $0.id, title: $0.status == .inProgress ? ($0.activeForm ?? $0.subject) : $0.subject, state: $0.status) }
            p.recent = Array(s.steps.suffix(5).reversed())
            // Claude Code records no "running" state, and "finished" is missing on an agent that was
            // interrupted, killed or died. So only what is known is said: Done (marked finished),
            // Stopped (a foreground agent whose transcript stopped by the newest interrupt; a
            // background one lives on through it), Running (written in the last 3 minutes), and
            // otherwise how long it has been quiet (a long tool call, or an end nobody wrote down).
            // ponytail: an agent moved to the background mid-run (Ctrl+B), then interrupted, shows Stopped.
            let interrupted = InspectorFormat.date(s.lastInterrupt)
            p.agents = snapshot.subagents.map { a in
                let quiet = a.updated.map { now.timeIntervalSince($0) } ?? .infinity
                let ended = a.finished || a.failed
                // A workflow's agent that never returned is stopped once its run is over.
                let cutOff = !ended && (a.runOver || !a.background && (interrupted.map { stop in a.updated.map { $0 <= stop.addingTimeInterval(5) } ?? true } ?? false))
                let running = !ended && !cutOff && quiet < 180
                // A workflow's agent has a label, not a task: its row says which run and phase it belongs to.
                let task = a.workflow.map { "Workflow " + $0 + (a.phase.map { " · " + $0 } ?? "") } ?? a.description
                return Agent(id: a.id, name: a.type, task: task, model: InspectorFormat.model(a.model), running: running,
                             finished: a.finished, stopped: cutOff, failed: a.failed, inWorkflow: a.workflow != nil, quietFor: ended || cutOff || running || !quiet.isFinite ? nil : quiet,
                             tokens: a.usage.total, started: a.started)
            }
            // Used = called (Skill tool, invoked_skills) or spent for (a slash command leaves only its replies' attribution).
            let used = Set(s.skillsUsed.keys).union(s.bySkill.filter { !$0.key.isEmpty && $0.value > 0 }.keys)
            p.skills = used.map { Skill(name: $0, uses: s.skillsUsed[$0] ?? 0, tokens: s.bySkill[$0].flatMap { $0 > 0 ? $0 : nil }) }
                .sorted { ($0.tokens ?? -1, $0.uses, $1.name) > ($1.tokens ?? -1, $1.uses, $0.name) }
            p.skillsAvailable = s.skillsAvailable.filter { !used.contains($0) }.sorted()
            p.plugins = s.plugins.map { name in
                Plugin(name: name, skills: s.skillsAvailable.filter { SessionSummary.pluginName($0) == name }.count, tokens: s.byPlugin[name].flatMap { $0 > 0 ? $0 : nil })
            }
            p.servers = s.mcp.values.map { Server(name: $0.name, state: $0.state, tools: $0.tools, calls: $0.calls, lastCall: InspectorFormat.date($0.lastCall),
                                         tokens: s.byServer[$0.key].flatMap { $0 > 0 ? $0 : nil }) }
                .sorted { ($0.calls, $1.name) > ($1.calls, $0.name) }
            p.updated = InspectorFormat.date(s.lastEvent)
            p.started = snapshot.ref.started
        }
        p.reportedDuration = status?.durationMs
        // The transcript tells where the context started; without one there is a used share only.
        p.contextSplit = .make(used: p.contextUsed, size: p.contextSize, fraction: p.contextFraction, start: s?.startContext,
                               memoryChars: s?.startMemoryChars ?? 0, skillsChars: s?.startSkillsChars ?? 0, mcpChars: s?.startMCPChars ?? 0,
                               compacted: s?.compacted ?? false)
        return p
    }

    /// A window by its length, as Codex reports it: 300 minutes → "5h limit", 10080 → "7d limit".
    /// One whose length is not said is named by its slot ("Primary limit"), so two such never share a name; with neither, "Plan limit".
    static func limitLabel(minutes: Int?, slot: String? = nil) -> String {
        guard let m = minutes, m > 0 else { return slot.map { $0.prefix(1).uppercased() + $0.dropFirst() + " limit" } ?? "Plan limit" }
        return m % 1440 == 0 ? "\(m / 1440)d limit" : m % 60 == 0 ? "\(m / 60)h limit" : "\(m)m limit"
    }

    /// Claude Code's window names in the design's words.
    static func limitLabel(_ name: String) -> String {
        switch name.lowercased() {
        case "5-hour window", "five_hour", "5h": "5h limit"
        case "weekly", "seven_day", "7-day window", "7d": "7d limit"
        default: name
        }
    }

    // MARK: Plan usage

    /// A plan window as the Usage card draws it, in the style of Claude's own Usage screen.
    struct PlanRow: Equatable, Identifiable {
        var id: String { label }
        /// Claude Code: "Current session", "All models", "Fable only"; another tool keeps its own ("5h limit").
        var label: String
        /// "Plan usage", or "Weekly limits" for Claude Code's weekly ones (as its Usage screen groups them).
        var group: String
        var percent: Int
        var resetsAt: Date?
        /// The window's length; nil = not known (and nothing is projected).
        var window: TimeInterval?
        var tone: Tone
    }

    /// Plain (the bar's accent), amber from 75 %, red from 90 %: the footer and the bars alike.
    static func limitTone(_ percent: Int) -> Tone { percent >= 90 ? .danger : percent >= 75 ? .warning : .plain }

    /// "5h limit" → 5 hours: every source's window is named by `limitLabel`, so its length is in its name.
    static func windowLength(_ label: String) -> TimeInterval? {
        guard label.hasSuffix(" limit"), let n = Int(label.dropLast(7)), n > 0 else { return nil }
        switch label.dropLast(6).last {
        case "m": return Double(n) * 60
        case "h": return Double(n) * 3600
        case "d": return Double(n) * 86_400
        default: return nil
        }
    }

    /// The plan windows, then the per-model ones (always weekly).
    var planRows: [PlanRow] {
        let claude = provider == .claudeCode, week: TimeInterval = 7 * 86_400
        return limits.map { l in
            let window = Self.windowLength(l.label)
            let label = claude && window == 5 * 3600 ? "Current session" : claude && window == week ? "All models" : l.label
            return PlanRow(label: label, group: claude && window == week ? "Weekly limits" : "Plan usage", percent: l.percent, resetsAt: l.resetsAt, window: window, tone: Self.limitTone(l.percent))
        } + modelLimits.map { PlanRow(label: $0.label, group: "Weekly limits", percent: $0.percent, resetsAt: $0.resetsAt, window: week, tone: Self.limitTone($0.percent)) }
    }

    /// "At this pace you'll run out tomorrow afternoon, before Sunday's reset.", from the pace
    /// since the window began, as `reading` (when the figure was read) saw it. nil when it lasts
    /// to the reset, or there is too little to go on: under 10 % used, less than an hour of a
    /// weekly window (a quarter of an hour of a shorter one), or an end already past.
    static func projection(percent: Int, resetsAt: Date?, window: TimeInterval?, reading: Date, now: Date, zone: TimeZone = .current) -> String? {
        // (All used up never gets past `end > now`: its end is when it was read.)
        guard let resetsAt, let window, window > 0, percent >= 10 else { return nil }
        let start = resetsAt.addingTimeInterval(-window), elapsed = reading.timeIntervalSince(start)
        // (A reading after the reset never gets here: its end would be after the reset too.)
        guard elapsed >= (window >= 86_400 ? 3600 : 900) else { return nil }
        let end = start.addingTimeInterval(elapsed * 100 / Double(percent))
        guard end < resetsAt, end > now else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        func days(to date: Date) -> Int { calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0 }
        func said(_ format: String, _ date: Date) -> String { f.dateFormat = format; return f.string(from: date) }
        // Down to the quarter hour (a projection is no clock), never before now: rounding up could
        // pass the reset or midnight, and an old reading's end can round to a time already past.
        // (Down never passes the reset: `end` is before it.)
        let around = max(Date(timeIntervalSince1970: (end.timeIntervalSince1970 / 900).rounded(.down) * 900), now)
        let part = dayPart(calendar.component(.hour, from: around))
        let when = switch days(to: around) {
        case 0: "today around " + said("HH:mm", around)
        case 1: "tomorrow " + part
        default: said("EEEE", around) + " " + part
        }
        // On the end's own day the reset is named by its time ("Monday morning, before Monday's reset" says less).
        let reset = days(to: resetsAt) == days(to: around) ? "the " + said("HH:mm", resetsAt) + " reset" : said("EEEE", resetsAt) + "'s reset"
        return "At this pace you'll run out \(when), before \(reset)."
    }

    /// Before 12, 12 to 18, after 18.
    static func dayPart(_ hour: Int) -> String { hour < 12 ? "morning" : hour < 18 ? "afternoon" : "evening" }

    /// The Usage card's heads-up: a line per window that would run out before its reset, the
    /// longest window first; with more than one, each names its window.
    func headsUp(now: Date, zone: TimeZone = .current) -> [String] {
        let reading = limitsCached ? (limitsFetched ?? now) : now
        let lines = planRows.enumerated().sorted { ($0.element.window ?? 0, -$0.offset) > ($1.element.window ?? 0, -$1.offset) }.compactMap { _, row in
            Self.projection(percent: row.percent, resetsAt: row.resetsAt, window: row.window, reading: reading, now: now, zone: zone).map { (row.label, $0) }
        }
        return lines.count == 1 ? [lines[0].1] : lines.map { "\($0.0): at" + $0.1.dropFirst(2) }
    }

    // MARK: Footer

    struct Segment: Equatable, Identifiable {
        enum Kind: String { case branch, model, activity, context, limits, elapsed, mcp, machine, folder }
        var id: Kind { kind }
        var kind: Kind
        var symbol: String
        var text: String
        var tone = Tone.plain
        /// Where a click goes.
        var opens: InspectorTab
        var section: InspectorSection?
        var help: String
    }

    /// Left to right as in the design: branch, provider and model, activity, context, time, MCP, machine.
    /// Unknown parts are left out; a plain terminal shows its branch, folder and machine.
    func segments(now: Date) -> [Segment] {
        var out: [Segment] = []
        if let branch = branch ?? commit {
            out.append(Segment(kind: .branch, symbol: "arrow.triangle.branch", text: branch, opens: .git, section: nil,
                               help: branch == commit ? "Detached at \(branch). Opens Git." : "What this tab's repository has checked out (a branch, or a commit). Opens Git; nothing is switched."))
        }
        // Stale forwarded figures are not put in the footer as if current (the inspector keeps them, labelled).
        guard let provider, forwardedState != .stale else {
            if let folder { out.append(Segment(kind: .folder, symbol: "folder", text: folder, tone: .muted, opens: .session, help: folder)) }
            out.append(Segment(kind: .machine, symbol: remote ? "network" : "cpu", text: machine, tone: .muted, opens: .session, help: remote ? "Remote host" : "This Mac"))
            return out
        }
        out.append(Segment(kind: .model, symbol: provider == .claudeCode ? "asterisk" : "sparkle", text: ([provider.short + (model.map { " · \($0)" } ?? "")] + modelExtras).joined(separator: " · "),
                           opens: .session, section: .usage,
                           help: "\(provider.rawValue)\(model.map { ", \($0)" } ?? "")\(forwardedFrom.map { ", on \($0), forwarded by the Termspace plugin there" } ?? ""). Opens the session; the model is not changed."))
        if let activity {
            out.append(Segment(kind: .activity, symbol: activityTone == .warning ? "hand.raised" : activityBusy ? "circle.dashed" : "moon.zzz",
                               text: activity, tone: activityTone, opens: .session, section: shows(.steps) ? .steps : .usage, help: "What the session reports it is doing."))
        }
        out.append(Segment(kind: .context, symbol: "gauge.with.dots.needle.33percent", text: "Context " + (contextPercent.map { "\($0)%" } ?? "—"),
                           tone: (contextPercent ?? 0) >= 85 ? .danger : (contextPercent ?? 0) >= 70 ? .warning : .plain, opens: .session, section: .usage,
                           help: contextPercent == nil ? "Context use is not reported yet (it comes with the first reply)." : "Current context window: \(contextText)"))
        if !limits.isEmpty {
            // "5h 26% · 7d 48%": the plan's windows, the fullest deciding the colour.
            let most = limits.map(\.percent).max() ?? 0
            // Cached figures an hour old or more say so here too: the plan may have moved on since.
            let age = limitsCached ? limitsFetched.map { now.timeIntervalSince($0) } : nil
            let old = age.flatMap { $0 >= 3600 ? " · " + InspectorFormat.age($0) : nil } ?? ""
            out.append(Segment(kind: .limits, symbol: "chart.bar", text: limits.map { $0.label.replacingOccurrences(of: " limit", with: "") + " \($0.percent)%" }.joined(separator: " · ") + old,
                               tone: Self.limitTone(most), opens: .session, section: .usage, help: limitsHelp(now: now)))
        }
        if let elapsed = elapsed(now: now) {
            out.append(Segment(kind: .elapsed, symbol: "clock", text: elapsed, opens: .session, section: .usage, help: elapsedHelp))
        }
        if !servers.isEmpty {
            out.append(Segment(kind: .mcp, symbol: "square.stack.3d.up", text: "MCP \(mcpConnected)", opens: .tools, section: .mcp,
                               help: "MCP servers seen connected in this session. Opens Tools."))
        }
        out.append(Segment(kind: .machine, symbol: remote ? "network" : "cpu", text: machine, tone: .muted, opens: .session,
                           help: remote ? "Remote host; nothing connects when clicked." : "This Mac"))
        return out
    }

    /// Whose figures the plan windows are, when each resets, and where they come from.
    func limitsHelp(now: Date) -> String {
        let resets = limits.compactMap { limit in limit.resetsAt.map { "\(limit.label) resets \(InspectorFormat.clock($0, now: now))" } }.joined(separator: ", ")
        return "Your plan's usage windows for the account \(provider?.rawValue ?? "the tool")\(forwardedFrom.map { " on \($0)" } ?? "") is signed in with; not this session's context."
            + (resets.isEmpty ? "" : " " + resets + ".") + (limitsSource(now: now).map { " " + $0 } ?? "")
    }

    /// "From Claude Code's own cache, fetched 3m ago." or "From Codex's newest request, 3m ago." for
    /// a stored reading; nil for the status line's live one.
    func limitsSource(now: Date) -> String? {
        guard limitsCached else { return nil }
        let age = limitsFetched.map { InspectorFormat.age(max(now.timeIntervalSince($0), 0)) }
        if provider == .codex { return "From Codex's newest request" + (age.map { ", " + $0 } ?? "") + "." }
        return "From \(provider?.rawValue ?? "the tool")'s own cache" + (age.map { ", fetched " + $0 } ?? "") + "."
    }

    /// What the Session tab says above forwarded figures that are stale; nil while they are current.
    func staleNote(now: Date) -> String? {
        guard forwardedState == .stale, let host = forwardedFrom else { return nil }
        return "Stale: Claude Code on \(host) last reported " + (updated.map { InspectorFormat.age(max(now.timeIntervalSince($0), 0)) } ?? "a while ago")
            + ". It may have ended without saying so (killed, or the connection lost); these are its last figures."
    }

    /// Where context, plan limits and cost come from, for the Tools tab's note. `statusLine`: one reports for this tab.
    func statusSources(statusLine: Bool) -> String {
        // A Claude status document left in a Codex tab is not where its figures come from.
        if provider == .codex { return "Context and plan limits: Codex's session file (its newest reply and request). Codex reports no cost." }
        if statusLine { return "Context, plan limits and cost: Claude Code's status line." }
        return limitsCached ? "Context and cost: Claude Code's status line (not set up in this tab). Plan limits: Claude Code's own cache of them."
            : "Context, plan limits and cost: Claude Code's status line (not set up in this tab)."
    }

    /// The Details card's notes on the figures (the Tools tab). `statusLine`: Claude Code's reports for this tab.
    func detailNotes(statusLine: Bool) -> [String] {
        let missing = notYetRead.isEmpty ? "" : " Not available yet: " + notYetRead.joined(separator: ", ") + "."
        if let host = forwardedFrom {
            return ["Model, context, cost and plan limits: Claude Code's status line on \(host), forwarded through the terminal by the Termspace plugin there.",
                    "Sent when a turn starts or ends, when Claude Code waits, and after a tool call (at most once a minute), so the figures can be a minute or a turn behind; \"Updated\" is when they arrived here.",
                    "Any program in the tab can print such a frame, so a status document or a transcript of this Mac's own outranks it." + missing]
        }
        if provider == .codex {
            return ["Tokens: Codex's own running total for the session's main thread (its newest count, never a sum of counts); input includes the part read from the cache. Subagent threads are not added.",
                    statusSources(statusLine: statusLine),
                    "Read from Codex's session file, an internal format that can change: lower confidence than a documented API." + missing]
        }
        return ["Tokens: every reply of the main conversation counted once, cache reads and writes included; subagents and advisor calls are kept apart.",
                "Attributed tokens: the replies made while a skill, plugin or MCP server was in use. They are part of the totals, not extra.",
                statusSources(statusLine: statusLine),
                "Read from the session's own files by a bounded transcript reader: lower confidence than telemetry." + missing]
            + (telemetry == nil ? [] : ["Telemetry: Claude Code's token counter, shown beside the transcript and never added to it. Claude Code hides the names of third-party skills and plugins "
                                        + "and of user-configured MCP servers and agents (sent as 'third-party' or 'custom'). Those buckets are shown as hidden and never matched to a named skill."
                                        + (telemetry?.partial == true ? " Some points were left out (a running total, or too many series), so its figures are a part." : "")])
            + [telemetryBuckets].compactMap { $0 }
    }

    /// The footer's texts, three spaces apart (what the self-test compares).
    func footerText(now: Date) -> String { segments(now: now).map(\.text).joined(separator: "   ") }
}

/// What fills the context window, in the style of Claude's own Usage screen. Claude Code computes
/// its parts live and writes none of them down, so only this much is known: what the context
/// started from (its first reply since the newest compaction) and the messages since, exactly;
/// inside the start, memory files, skills and MCP instructions estimated from their text.
struct ContextSplit: Equatable {
    enum Kind: String { case messages, memory, skills, mcp, system, start, used, free }
    struct Part: Equatable, Identifiable {
        var id: Kind { kind }
        var kind: Kind
        var tokens: Int
        /// From the length of a text, not a count ("≈").
        var estimated = false
        /// Of the window; nil = neither its size nor a percentage is reported.
        var share: Double?
    }
    var parts: [Part]
    var size: Int?
    var used: Int
    /// A compaction happened: the start holds its summary (the texts say so).
    var compacted = false

    /// Characters a token: measured against Claude Code's /context on 2026-11-12 (memory 2.5,
    /// skills 2.6, MCP instructions 3.3).
    static let charsPerToken = 2.7

    /// nil when no context is reported. `start` and the lengths come from a transcript; without
    /// one (Codex, a status line alone) the used part is one share, `fraction` when the source
    /// reports its own (Codex leaves out a part that is always there). With a transcript and a
    /// `fraction` too, the parts fill that fraction in proportion to their tokens: the status line's
    /// percentage (the header's) can be of another moment than the transcript's newest reply.
    /// A `fraction` gives the shares even without a window size (a status line's percentage alone).
    static func make(used: Int?, size: Int?, fraction: Double? = nil, start: Int? = nil, memoryChars: Int = 0, skillsChars: Int = 0, mcpChars: Int = 0,
                     compacted: Bool = false) -> ContextSplit? {
        guard let used, used >= 0 else { return nil }
        let size = size.flatMap { $0 > 0 ? $0 : nil }
        // (Nothing used has no proportions: 0, not 0 / 0.)
        func share(_ tokens: Int) -> Double? { fraction.map { used > 0 ? $0 * Double(tokens) / Double(used) : 0 } ?? size.map { Double(tokens) / Double($0) } }
        var parts: [Part] = []
        if let start {
            // After a compaction the newest reply can send less than the first did: never below 0.
            let base = min(max(start, 0), used)
            parts.append(Part(kind: .messages, tokens: used - base, share: share(used - base)))
            var left = base
            for (kind, chars) in [(Kind.memory, memoryChars), (.skills, skillsChars), (.mcp, mcpChars)] where chars > 0 {
                let tokens = min(Int((Double(chars) / charsPerToken).rounded()), left)
                left -= tokens
                parts.append(Part(kind: kind, tokens: tokens, estimated: true, share: share(tokens)))
            }
            // The rest of the start: an estimate too once a part of it is one.
            let estimated = parts.count > 1
            parts.append(Part(kind: estimated ? .system : .start, tokens: left, estimated: estimated, share: share(left)))
        } else {
            parts.append(Part(kind: .used, tokens: used, share: share(used))) // the source's own fraction where it reports one
        }
        if let size {
            let usedShare = parts.reduce(0) { $0 + ($1.share ?? 0) }
            parts.append(Part(kind: .free, tokens: max(size - used, 0), share: max(1 - usedShare, 0)))
        }
        return ContextSplit(parts: parts, size: size, used: used, compacted: compacted)
    }

    /// What the bar draws: the parts but free space and empty ones (no tokens, or a share of 0);
    /// with none of them but a reported fraction (a percentage without token counts, or a status
    /// line of another moment than a reply of 0), that fraction as one used part.
    static func barParts(_ split: ContextSplit?, fraction: Double?) -> [Part] {
        let drawn = (split?.parts ?? []).filter { $0.kind != .free && $0.tokens > 0 && $0.share != 0 }
        return drawn.isEmpty ? fraction.flatMap { $0 > 0 ? [Part(kind: .used, tokens: 0, share: $0)] : nil } ?? [] : drawn
    }

    static func title(_ kind: Kind, compacted: Bool = false) -> String {
        switch kind {
        case .messages: "Messages"
        case .memory: "Memory files"
        case .skills: "Skills"
        case .mcp: "MCP server instructions"
        case .system: compacted ? "Compaction summary and tools" : "System prompt and tools"
        case .start: "Session start"
        case .used: "Used"
        case .free: "Free space"
        }
    }

    static func help(_ kind: Kind, compacted: Bool = false) -> String {
        // After a compaction its summary takes the first prompt's place in the start.
        let first = compacted ? "first reply after the compaction" : "first reply", prompt = compacted ? "the compaction summary" : "the first prompt"
        return switch kind {
        case .messages: "Everything since the session's first reply (or since the newest compaction): prompts, replies, tool calls and results."
        case .memory, .skills, .mcp: "Estimated from the length of their text; Claude Code's /context gives the exact figure."
        case .system: "The rest of what the \(first) sent: the system prompt, tool definitions and \(prompt) (an estimate, as the parts above are)."
        case .start: "What the \(first) sent: the system prompt, tools, memory files, the skills list and \(prompt)."
        case .used: "What the newest reply sent. This source does not say what it is made of."
        case .free: "The window's size less what is used."
        }
    }

    /// "≈8.7k", "48k"; with the share of the window when known: "48k 24.0%".
    static func text(_ part: Part) -> String {
        (part.estimated ? "≈" : "") + InspectorFormat.tokens(part.tokens) + (part.share.map { String(format: " %.1f%%", $0 * 100) } ?? "")
    }
}

// MARK: - The diff

/// One line of a read-only unified diff, with its numbers in the old and the new file.
struct DiffRow: Equatable, Identifiable {
    enum Kind: Equatable { case meta, hunk, added, removed, context, note }
    let id: Int
    var kind: Kind
    var old: Int?
    var new: Int?
    /// Without git's "+", "-" or " " in front.
    var text: String
}

enum DiffModel {
    /// The rows of `git diff` output: file headers dropped (the panel names the file), metadata
    /// kept (renames, modes, "Binary files differ"), hunks numbered from their "@@" line. A
    /// combined diff (a conflict, "@@@") has two marker columns and gets no line numbers.
    static func rows(_ text: String, limit: Int = 4000) -> (rows: [DiffRow], hunks: [Int], more: Bool) {
        var rows: [DiffRow] = [], hunks: [Int] = []
        var old = 0, new = 0, inHunk = false, markers = 1, numbered = true
        // By "\n" through Foundation: Swift keeps "\r\n" as one Character, so a CRLF file would not split.
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        for whole in lines {
            let line = Substring(whole.hasSuffix("\r") ? String(whole.dropLast()) : whole)
            if rows.count >= limit { return (rows, hunks, true) }
            func add(_ kind: DiffRow.Kind, _ o: Int?, _ n: Int?, _ t: Substring) { rows.append(DiffRow(id: rows.count, kind: kind, old: o, new: n, text: String(t))) }
            if line.hasPrefix("diff ") { inHunk = false; continue }
            if line.hasPrefix("@@") {
                inHunk = true
                markers = line.prefix { $0 == "@" }.count - 1
                if markers == 1, let (o, n) = hunkStart(line) { old = o; new = n; numbered = true } else { numbered = false }
                hunks.append(rows.count)
                add(.hunk, nil, nil, line)
                continue
            }
            guard inHunk else {
                if line.hasPrefix("index ") || line.hasPrefix("--- ") || line.hasPrefix("+++ ") { continue }
                add(.meta, nil, nil, line)
                continue
            }
            // "\ No newline at end of file" belongs to the line before; it moves neither count.
            if line.hasPrefix("\\") { add(.note, nil, nil, line); continue }
            let marks = line.prefix(markers), body = line.dropFirst(min(markers, line.count))
            if marks.contains("+") {
                add(.added, nil, numbered ? new : nil, body); new += 1
            } else if marks.contains("-") {
                add(.removed, numbered ? old : nil, nil, body); old += 1
            } else {
                add(.context, numbered ? old : nil, numbered ? new : nil, body); old += 1; new += 1
            }
        }
        return (rows, hunks, false)
    }

    /// "@@ -42,7 +42,15 @@ …" → (42, 42); a count may be left out ("@@ -1 +1 @@").
    static func hunkStart(_ line: Substring) -> (Int, Int)? {
        let fields = line.split(separator: " ")
        guard fields.count >= 3, fields[1].hasPrefix("-"), fields[2].hasPrefix("+"),
              let o = Int(fields[1].dropFirst().prefix { $0 != "," }), let n = Int(fields[2].dropFirst().prefix { $0 != "," }) else { return nil }
        return (o, n)
    }

    /// What a diff compares, in the design's words.
    static func comparison(_ area: GitFile.Area) -> String {
        switch area {
        case .staged: "HEAD ↔ Index"
        case .unstaged: "Index ↔ Working tree"
        case .untracked: "New file, not tracked yet"
        case .conflicted: "Conflict: both sides"
        }
    }
}

/// One row of a side-by-side diff: the old file's line on the left, the new file's on the right.
/// `across` rows (hunk headers, metadata, the app's own notes) are drawn once over both halves.
/// The id is the row's first unified id, so `rows(_:).hunks` finds the same header in both views.
struct SplitRow: Equatable, Identifiable { let id: Int; var left: DiffRow?; var right: DiffRow?; var across = false }

extension DiffModel {
    /// Git's own text: every git run has LC_ALL=C (GitChanges.run), so it is never translated.
    static let noNewline = "\\ No newline at end of file"
    /// The narrowest diff card that gets the side-by-side choice: about 39 characters a side.
    static let splitWidth: CGFloat = 700
    static func fitsSplit(_ width: CGFloat) -> Bool { width >= splitWidth }
    /// Both an old and a new side to show: not a new or deleted file, a conflict, binary or a message.
    static func splittable(_ rows: [DiffRow]) -> Bool { rows.contains { $0.old != nil } && rows.contains { $0.new != nil } }

    /// Pairs in order within each run of changes (git does not say which removed line became which
    /// added one); the shorter side gets blanks. A no-newline note stays with the line it follows.
    static func split(_ rows: [DiffRow]) -> [SplitRow] {
        var out: [SplitRow] = [], old: [DiffRow] = [], new: [DiffRow] = []
        func flush() {
            for i in 0..<max(old.count, new.count) {
                let l = i < old.count ? old[i] : nil, r = i < new.count ? new[i] : nil
                out.append(SplitRow(id: min(l?.id ?? .max, r?.id ?? .max), left: l, right: r))
            }
            (old, new) = ([], [])
        }
        // Git puts at most one note after a line, so the row before a note is never a note.
        var previous: DiffRow.Kind?
        for row in rows {
            let ownNote = row.kind == .note && row.text == noNewline
            switch row.kind {
            case .removed: old.append(row)
            case .added: new.append(row)
            case .note where ownNote && previous == .removed: old.append(row)
            case .note where ownNote && previous == .added: new.append(row)
            case .context, .note where ownNote && previous == .context:
                flush(); out.append(SplitRow(id: row.id, left: row, right: row))
            default: flush(); out.append(SplitRow(id: row.id, left: row, right: row, across: true))
            }
            previous = row.kind
        }
        flush()
        return out
    }

    /// What VoiceOver reads for a split row: both sides in one sentence; a blank side is not read.
    static func spoken(_ row: SplitRow) -> String {
        func side(_ r: DiffRow, _ number: Int?) -> String {
            guard let number else { return r.text } // a note has no number
            return "Line \(number)\(r.kind == .removed ? " removed" : r.kind == .added ? " added" : ""): \(r.text)"
        }
        if let r = row.left, row.across || row.left == row.right { // one line shown on both sides: read once
            if let o = r.old, let n = r.new, o != n { return "Line \(o), new \(n): \(r.text)" }
            return side(r, r.old)
        }
        return [row.left.map { side($0, $0.old) }, row.right.map { side($0, $0.new) }].compactMap { $0 }.joined(separator: ". ")
    }

    /// The side-by-side pairing, on git's real outputs (captured from git 2.54 in a scratch
    /// repository) and the app's own note. Run in the Git panel's check. Empty = all good.
    static func splitSelfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ got: String, _ want: String, _ what: String) { if got != want { failed.append("\(what): \"\(got)\", want \"\(want)\"") } }
        // "[text]" is a row across both halves; a side is <number><marker><text>, "\" the no-newline note, "_" a blank.
        func show(_ s: [SplitRow]) -> String {
            func side(_ r: DiffRow?, old: Bool) -> String {
                guard let r else { return "_" }
                if r.kind == .note { return "\\" }
                return "\((old ? r.old : r.new).map(String.init) ?? "")\(r.kind == .removed ? "-" : r.kind == .added ? "+" : " ")\(r.text)"
            }
            return s.map { $0.across ? "[\($0.left?.text ?? "?")]" : side($0.left, old: true) + "|" + side($0.right, old: false) }.joined(separator: " ; ")
        }
        let cases: [(String, String, String)] = [
            ("runs of changes", "diff --git a/m b/m\nindex 1..2 100644\n--- a/m\n+++ b/m\n@@ -1,4 +1,5 @@\n a\n-b\n-c\n+X\n+Y\n+Z\n d\n",
             "[@@ -1,4 +1,5 @@] ; 1 a|1 a ; 2-b|2+X ; 3-c|3+Y ; _|4+Z ; 4 d|5 d"),
            ("both sides lack a newline", "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n\\ No newline at end of file\n", "[@@ -1,2 +1,2 @@] ; 1 a|1 a ; 2-b|2+c ; \\|\\"),
            ("the old side lacks a newline", "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n", "[@@ -1,2 +1,2 @@] ; 1 a|1 a ; 2-b|2+b ; \\|_"),
            ("the new side lacks a newline", "@@ -1,2 +1,2 @@\n a\n-b\n+b\n\\ No newline at end of file\n", "[@@ -1,2 +1,2 @@] ; 1 a|1 a ; 2-b|2+b ; _|\\"),
            ("a context line lacks a newline", "@@ -1,2 +1,2 @@\n-keep\n+new\n old\n\\ No newline at end of file\n", "[@@ -1,2 +1,2 @@] ; 1-keep|1+new ; 2 old|2 old ; \\|\\"),
            ("the app's own note runs across", "@@ -1,2 +1,2 @@\n-x\n+y\n z\n\\ The diff is longer than 2 MB; the rest is not shown.\n",
             "[@@ -1,2 +1,2 @@] ; 1-x|1+y ; 2 z|2 z ; [\\ The diff is longer than 2 MB; the rest is not shown.]"),
            ("a rename's metadata", "diff --git a/o b/n\nsimilarity index 90%\nrename from o\nrename to n\nindex 1..2 100644\n--- a/o\n+++ b/n\n@@ -1 +1 @@\n-x\n+y\n",
             "[similarity index 90%] ; [rename from o] ; [rename to n] ; [@@ -1 +1 @@] ; 1-x|1+y"),
            ("a hunk that ends in changes", "@@ -1 +1 @@\n-x\n+y\n@@ -9 +9 @@\n-p\n+q\n", "[@@ -1 +1 @@] ; 1-x|1+y ; [@@ -9 +9 @@] ; 9-p|9+q"),
            ("two hunks", "diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -42,3 +42,4 @@ struct X {\n a\n-b\n+c\n+d\n\\ No newline at end of file\n e\n@@ -1 +1 @@\n-x\n+y\n",
             "[@@ -42,3 +42,4 @@ struct X {] ; 42 a|42 a ; 43-b|43+c ; _|44+d ; _|\\ ; 44 e|45 e ; [@@ -1 +1 @@] ; 1-x|1+y"),
        ]
        var splits: [String: [SplitRow]] = [:]
        for (name, text, want) in cases {
            let p = rows(text), s = split(p.rows)
            splits[name] = s
            expect(show(s), want, name)
            // ‹ › scroll to the same ids in both views: each hunk's id is the across row of its header.
            let found = p.hunks.allSatisfy { h in s.contains { $0.id == h && $0.across && $0.left?.kind == .hunk } }
            if Set(s.map(\.id)).count != s.count || !found { failed.append("\(name): ids \(s.map(\.id)), hunks \(p.hunks)") }
        }
        expect(splits["runs of changes"].map { $0.map { "\($0.id)" }.joined(separator: ",") } ?? "", "0,1,2,3,6,7", "a pair takes its first line's id")
        expect(splits["the new side lacks a newline"].map { $0.map { "\($0.id)" }.joined(separator: ",") } ?? "", "0,1,2,4", "a note beside a blank keeps its own id")
        let cut = rows("@@ -1,3 +1,3 @@\n-a\n-b\n-c\n+A\n+B\n+C\n", limit: 4)
        expect(show(split(cut.rows)) + " more=\(cut.more)", "[@@ -1,3 +1,3 @@] ; 1-a|_ ; 2-b|_ ; 3-c|_ more=true", "a diff cut inside a run of changes")
        // The panel's own cap: 4000 rows are shown whole, a row more is cut there.
        for (lines, want) in [(3999, "4000 false"), (4000, "4000 true")] {
            let r = rows("@@ -1 +1 @@\n" + String(repeating: " a\n", count: lines))
            expect("\(r.rows.count) \(r.more)", want, "the diff's cap, with \(lines + 1) rows")
        }
        for (text, want, what) in [("@@ -1 +1,2 @@\n a\n+b\n", true, "an append"), ("@@ -0,0 +1,2 @@\n+a\n+b\n", false, "a new file"), ("@@ -1,2 +0,0 @@\n-a\n-b\n", false, "a deleted file"),
                                   ("diff --cc c.txt\n@@@ -1,2 -1,2 +1,3 @@@\n  a\n+ b\n -c\n", false, "a conflict"),
                                   ("diff --git a/i.png b/i.png\nnew file mode 100644\nBinary files /dev/null and b/i.png differ\n", false, "a binary file")] {
            expect("\(splittable(rows(text).rows))", "\(want)", "side by side for \(what)")
        }
        expect("\(splittable(rows(cases[0].1).rows))", "true", "side by side for a changed file")
        expect(([699, 700, 568 - 24, 760 - 24] as [CGFloat]).map { "\(fitsSplit($0))" }.joined(separator: ","), "false,true,false,true", "the width that gets side by side")
        if let s = splits["two hunks"] {
            expect(s.map(spoken).joined(separator: " / "), "@@ -42,3 +42,4 @@ struct X { / Line 42: a / Line 43 removed: b. Line 43 added: c / Line 44 added: d / \\ No newline at end of file / "
                   + "Line 44, new 45: e / @@ -1 +1 @@ / Line 1 removed: x. Line 1 added: y", "what VoiceOver reads")
        }
        return failed
    }
}

// MARK: - Checks

extension SessionPresentation {
    /// The labels with the numbers of the owner's design brief (Demo-Session-State.json), the
    /// "unknown is not zero" rules, the footer, and the diff numbering. Empty = all good.
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ got: String?, _ want: String?, _ what: String) { if got != want { failed.append("\(what): \"\(got ?? "nil")\", want \"\(want ?? "nil")\"") } }
        let now = Date(timeIntervalSince1970: 1_794_446_100) // 2026-11-12T01:15:00Z
        let fixture = preview(now: now)
        let p = make(snapshot: fixture.snapshot, status: fixture.status, git: fixture.git, waiting: false, working: true, now: now)
        expect(p.contextText, "37% · 74k / 200k", "context")
        expect(p.mainTokens.map { InspectorFormat.tokens($0.total) }, "128.6k", "main session tokens")
        expect(p.planSummary, "2 of 4 complete", "steps")
        expect(p.limits.map { "\($0.label) \($0.percent)%" }.joined(separator: ", "), "5h limit 26%, 7d limit 48%", "plan windows")
        expect(p.mcpText, "3 connected", "MCP")
        expect(p.skillsHeader, "2 used · 8 available", "skills")
        expect(p.skills.map { "\($0.name) \($0.tokens.map(InspectorFormat.tokens) ?? "Not reported")" }.joined(separator: ", "),
               "swiftui-layout 24.1k, ui-testing Not reported", "attributed tokens")
        expect(p.changesText, "4 files · +126 −24", "changes (one file staged and unstaged counted once)")
        var uncounted = fixture.git
        uncounted.files = [GitFile(path: "new.txt", area: .untracked, code: "?")]
        uncounted.totalFiles = 1
        expect(make(snapshot: nil, status: nil, git: uncounted, waiting: false, working: false, now: now).changesText, "1 file", "a new file alone: no \"+0 −0\"")
        uncounted.files.append(GitFile(path: "a.png", area: .unstaged, code: "M"))
        uncounted.files.append(GitFile(path: "b.txt", area: .unstaged, code: "M", added: 3, removed: 1))
        uncounted.totalFiles = 3
        expect(make(snapshot: nil, status: nil, git: uncounted, waiting: false, working: false, now: now).changesText, "3 files · +3 −1+", "a binary file makes the sums a part")
        for reported in [29.0, 57, 58] {
            expect(make(snapshot: nil, status: ClaudeStatus(contextUsedPercent: reported), git: nil, waiting: false, working: false, now: now).contextPercent.map { "\($0)" },
                   "\(Int(reported))", "a reported percentage is shown as reported")
        }
        var unread = fixture.snapshot
        unread.summary = SessionSummary()
        expect(make(snapshot: unread, status: nil, git: nil, waiting: false, working: false, now: now).skillsText, "—", "a transcript with nothing read: tool counts not 0")
        var capped = fixture.git
        capped.totalFiles = 600
        expect(make(snapshot: nil, status: nil, git: capped, waiting: false, working: false, now: now).changesText, "4+ files · +126 −24+", "a capped list: files and sums both marked partial")
        expect(make(snapshot: unread, status: nil, git: nil, waiting: false, working: false, now: now).mainTokens.map { "\($0.total)" }, nil, "no reply read: tokens not reported, not 0")
        expect(p.agentsSummary, "1 running · 2", "subagents")
        var stale = fixture.snapshot
        stale.ref.state = "idle"
        stale.subagents = [SubagentInfo(id: "old", type: "Explorer", description: "", model: nil, finished: false, usage: TokenUsage(), started: now.addingTimeInterval(-90_000),
                                        updated: now.addingTimeInterval(-86_000))]
        let idle = make(snapshot: stale, status: nil, git: nil, waiting: false, working: false, now: now).agents.first
        expect(idle.map { "\($0.running) \($0.finished) \($0.quietFor.map { Int($0) } ?? -1)" }, "false false 86000", "an unfinished subagent untouched for a day is quiet, not running")
        var justCut = fixture.snapshot
        justCut.summary.lastInterrupt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-10))
        justCut.subagents = [SubagentInfo(id: "cut", type: "Tester", description: "", model: nil, finished: false, usage: TokenUsage(),
                                          started: now.addingTimeInterval(-60), updated: now.addingTimeInterval(-12))]
        expect(make(snapshot: justCut, status: nil, git: nil, waiting: false, working: true, now: now).agents.first.map { "\($0.running) \($0.stopped)" }, "false true",
               "a subagent cut off by an interrupt seconds ago is stopped at once")
        justCut.subagents[0].background = true
        expect(make(snapshot: justCut, status: nil, git: nil, waiting: false, working: true, now: now).agents.first.map { "\($0.running)" }, "true",
               "a background subagent lives on through an interrupt of the main turn")
        justCut.subagents[0].updated = now.addingTimeInterval(-240)
        expect(make(snapshot: justCut, status: nil, git: nil, waiting: false, working: false, now: now).agents.first.map { "\($0.running) \($0.stopped) \($0.quietFor.map { Int($0) } ?? -1)" },
               "false false 240", "a background subagent quiet for 4 minutes is shown as quiet, neither running nor stopped")
        // A workflow's agents: named by their label, with the run and phase as their task; one that
        // failed says so, and none of them is cut off by an interrupt of the main turn.
        var flow = justCut
        flow.subagents = [SubagentInfo(id: "w1", type: "review:bugs", description: "", model: nil, finished: false, usage: TokenUsage(), started: now.addingTimeInterval(-60),
                                       updated: now.addingTimeInterval(-12), background: true, workflow: "review-changes", phase: "Review"),
                          SubagentInfo(id: "w2", type: "review:perf", description: "", model: nil, finished: false, usage: TokenUsage(), started: now.addingTimeInterval(-60),
                                       updated: now.addingTimeInterval(-12), background: true, failed: true, workflow: "wf_1"),
                          SubagentInfo(id: "w3", type: "audit:late", description: "", model: nil, finished: false, usage: TokenUsage(), started: now.addingTimeInterval(-60),
                                       updated: now.addingTimeInterval(-12), background: true, workflow: "audit", runOver: true),
                          SubagentInfo(id: "w4", type: "audit:files", description: "", model: nil, finished: true, usage: TokenUsage(), started: now.addingTimeInterval(-60),
                                       updated: now.addingTimeInterval(-12), background: true, workflow: "audit", runOver: true)]
        let flowed = make(snapshot: flow, status: nil, git: nil, waiting: false, working: true, now: now)
        expect("\(flowed.agents.map(\.inWorkflow)) \(p.agents.map(\.inWorkflow))", "[true, true, true, true] [false, false]", "a workflow's agents are marked as such, the session's own are not")
        expect(flowed.agents.map { "\($0.name) | \($0.task) | \($0.running) \($0.failed) \($0.stopped) \($0.quietFor == nil)" }.joined(separator: "; "),
               "review:bugs | Workflow review-changes · Review | true false false true; review:perf | Workflow wf_1 | false true false true; "
                + "audit:late | Workflow audit | false false true true; audit:files | Workflow audit | false false false true",
               "a workflow's agents; one that never returned is stopped once its run is over, one that did is done")
        expect(flowed.agentsSummary, "1 running · 4", "a failed or stopped agent is not running")
        // No status line here: the plan windows come from Claude Code's own cache, and say so.
        var cache = fixture.snapshot
        cache.cachedLimits = CachedLimits(limits: [ClaudeStatus.Limit(name: "Weekly", usedPercent: 98.7, resetsAt: now.addingTimeInterval(400_000)),
                                                   ClaudeStatus.Limit(name: "5-hour window", usedPercent: 10, resetsAt: now.addingTimeInterval(-5))],
                                          fetched: now.addingTimeInterval(-200))
        let fromCache = make(snapshot: cache, status: nil, git: nil, waiting: false, working: false, now: now)
        expect("\(fromCache.limitsNote) " + fromCache.limits.map { "\($0.label) \($0.percent)%" }.joined(separator: ", ") + " | " + (fromCache.limitsSource(now: now) ?? "nil"),
               "shown 7d limit 98% | From Claude Code's own cache, fetched 3m ago.", "cached plan windows without a status line; one past its reset is over")
        expect(fromCache.segments(now: now).first { $0.kind == .limits }.map { "\($0.text) \($0.tone)" }, "7d 98% danger", "the footer shows the weekly window, red when nearly used up")
        cache.cachedLimits?.fetched = now.addingTimeInterval(-7_300)
        expect(make(snapshot: cache, status: nil, git: nil, waiting: false, working: false, now: now).segments(now: now).first { $0.kind == .limits }?.text, "7d 98% · 2h ago",
               "cached figures an hour old or more carry their age in the footer")
        cache.cachedLimits?.fetched = now.addingTimeInterval(-200)
        expect(fromCache.statusSources(statusLine: false) + " | " + fromCache.statusSources(statusLine: true) + " | " + p.statusSources(statusLine: false),
               "Context and cost: Claude Code's status line (not set up in this tab). Plan limits: Claude Code's own cache of them. | "
                + "Context, plan limits and cost: Claude Code's status line. | Context, plan limits and cost: Claude Code's status line (not set up in this tab).",
               "the Tools note names the source the limits really have")
        let both = make(snapshot: cache, status: fixture.status, git: nil, waiting: false, working: false, now: now)
        expect(both.limits.map { "\($0.label) \($0.percent)%" }.joined(separator: ", ") + " \(both.limitsCached)", "5h limit 26%, 7d limit 48% false", "the status line's own windows win over the cache")
        var silent = fixture.status
        silent.limits = []
        let keyed = make(snapshot: cache, status: silent, git: nil, waiting: false, working: false, now: now)
        expect("\(keyed.limitsNote) \(keyed.limits.count) \(keyed.limitsCached)", "notReported 0 false", "a status line that reports no windows (an API key): the account's cached ones are not this session's")
        var past = fixture.status
        past.limits = past.limits.map { var l = $0; l.resetsAt = now.addingTimeInterval(-1); return l }
        expect("\(make(snapshot: cache, status: past, git: nil, waiting: false, working: false, now: now).limitsNote)", "reset", "the status line's windows just reset: its next report is waited for")
        cache.cachedLimits?.limits.removeFirst()
        let over = make(snapshot: cache, status: nil, git: nil, waiting: false, working: false, now: now)
        expect("\(over.limitsNote) \(over.limitsCached) \(over.segments(now: now).contains { $0.kind == .limits })", "needsSetup false false", "only cached windows that are over: nothing shown")
        var noTranscript = fixture.snapshot
        noTranscript.subagents = [SubagentInfo(id: "new", type: "Explore", description: "", model: nil, finished: false, usage: TokenUsage(), started: nil, updated: nil)]
        let unknown = make(snapshot: noTranscript, status: nil, git: nil, waiting: false, working: false, now: now).agents.first
        expect(unknown.map { "\($0.running) \($0.quietFor == nil)" }, "false true", "a subagent with no transcript yet has no quiet time (no infinity to show)")
        var slash = fixture.snapshot
        slash.summary.bySkill["amar-kit:handover"] = 5_000
        let viaSlash = make(snapshot: slash, status: nil, git: nil, waiting: false, working: false, now: now)
        expect(viaSlash.skills.first { $0.name == "amar-kit:handover" }.map { "\($0.uses) \($0.tokens ?? -1)" }, "0 5000", "a skill run as a slash command is used, with its tokens")
        expect(p.activity, "Run tests", "activity: the running tool call's own title")
        expect(p.footerText(now: now), "feat/session-ui   Claude · Opus · ultracode   Run tests   Context 37%   5h 26% · 7d 48%   12m 48s   MCP 3   \(InspectorFormat.machine)", "footer")
        expect(p.servers.first.flatMap { $0.lastCall }.map { InspectorFormat.age(now.timeIntervalSince($0)) }, "40s ago", "last MCP call")
        expect(p.servers.map { "\($0.name) \($0.tokens.map(InspectorFormat.tokens) ?? "nil")" }.joined(separator: ", "), "GitHub 4.1k, Playwright nil, Context7 nil", "MCP attributed tokens, by the server's key")
        // Nothing reported is not zero.
        let empty = make(snapshot: nil, status: ClaudeStatus(), git: nil, waiting: true, working: false, now: now)
        expect(empty.contextText, "—", "no context reported")
        expect([empty.skillsText, empty.pluginsText, empty.mcpText].joined(separator: " "), "— — —", "status line only: tool counts not read, not 0")
        expect(empty.footerText(now: now), "Claude   Waiting for input   Context —   \(InspectorFormat.machine)", "footer before the first reply")
        expect("\(empty.limitsNote)", "notReported", "no plan windows reported")
        expect(make(snapshot: nil, status: nil, git: nil, waiting: false, working: false, now: now).skillsText, "—", "a plain terminal has no skill count")
        // The provider seam: who speaks, from where, and which sections that source can fill.
        let plain = make(snapshot: nil, status: nil, git: nil, waiting: false, working: false, now: now)
        expect([p.provider?.rawValue, empty.provider?.rawValue, plain.provider?.rawValue].map { $0 ?? "nil" }.joined(separator: ", "), "Claude Code, Claude Code, nil", "provider")
        expect([p.source?.label, empty.source?.label, plain.source?.label].map { $0 ?? "nil" }.joined(separator: ", "), "session transcript, Claude Code's status line, nil",
               "source: the transcript when one is read, else the status line")
        expect("\(InspectorSection.allCases.allSatisfy(p.shows)) \(p.shows(.subagents))", "true true", "a Claude session shows every section")
        var partial = p
        partial.source?.unsupported = [.subagents, .mcp]
        expect(InspectorSection.allCases.filter { !partial.shows($0) }.map(\.rawValue).joined(separator: ","), "subagents,mcp", "a source's unsupported sections are hidden, the rest shown")
        partial.source?.unsupportedNote = "Not forwarded."
        expect([partial.unsupportedNote(in: [.steps, .subagents]), partial.unsupportedNote(in: [.usage, .skills]), p.unsupportedNote(in: [.mcp])].map { $0 ?? "nil" }.joined(separator: ", "),
               "Not forwarded., nil, nil", "the unsupported note shows only in a tab that hides something")
        expect(partial.segments(now: now).first { $0.kind == .activity }.map { "\($0.section.map(\.rawValue) ?? "nil")" }, "steps", "activity opens the steps")
        partial.source?.unsupported = [.steps]
        expect(partial.segments(now: now).first { $0.kind == .activity }.map { "\($0.section.map(\.rawValue) ?? "nil")" }, "usage", "activity opens usage when the source has no steps")
        expect(p.notYetRead.joined(separator: ", "), "other AI tools", "not yet read (each data step deletes its own item)")
        expect([AIProvider.claudeCode, .codex, .gemini].map(\.short).joined(separator: " "), "Claude Codex Gemini", "provider short names")
        expect(p.segments(now: now).first { $0.kind == .model }?.help, "Claude Code, Opus. Opens the session; the model is not changed.", "the model segment names the provider")
        expect(fromCache.limitsHelp(now: now), "Your plan's usage windows for the account Claude Code is signed in with; not this session's context. "
               + "7d limit resets \(InspectorFormat.clock(now.addingTimeInterval(400_000), now: now)). From Claude Code's own cache, fetched 3m ago.", "limits help")
        var otherTool = fromCache
        otherTool.provider = .codex
        let otherTexts = otherTool.limitsHelp(now: now) + " " + (otherTool.limitsSource(now: now) ?? "")
        expect("\(otherTexts.contains("Codex")) \(otherTexts.contains("Claude"))", "true false", "the limits texts name the provider they come from")
        var reset = fixture.status
        reset.limits = reset.limits.map { var l = $0; l.resetsAt = now.addingTimeInterval(-1); return l }
        expect("\(make(snapshot: nil, status: reset, git: nil, waiting: false, working: false, now: now).limitsNote)", "reset", "every window past its reset")
        let shell = make(snapshot: nil, status: nil, git: fixture.git, waiting: false, working: false, folder: "~/demo", remoteHost: "ubuntu-atlas", now: now)
        expect(shell.footerText(now: now), "feat/session-ui   ~/demo   ubuntu-atlas", "a plain remote terminal")
        expect("\(over.limitsGap?.offersSetup ?? false) \(make(snapshot: nil, status: reset, git: nil, waiting: false, working: false, now: now).limitsGap?.text ?? "nil")",
               "true The plan window has just reset. Claude Code reports the new figures with its next reply.", "Claude Code's setup step is offered where its status line would bring the windows")

        // Codex (rules 2 and 5): what its session file says, and nothing of Claude's.
        let iso = ISO8601DateFormatter()
        var cs = CodexSummary()
        (cs.sessionID, cs.cwd, cs.version, cs.model, cs.effort, cs.busy) = ("t1", "/work/parser", "0.166.0", "gpt-6.1-sol", "xhigh", true)
        cs.total = CodexTokens(input: 54427, cachedInput: 31168, output: 505, reasoningOutput: 200, total: 54932)
        cs.last = CodexTokens(input: 30000, cachedInput: 24000, output: 500, reasoningOutput: 200, total: 30500)
        cs.contextWindow = 475_000
        // Codex's 5-hour window is over; its weekly one is not.
        cs.limits = [CodexWindow(minutes: 300, usedPercent: 12.5, resetsAt: now.addingTimeInterval(-5)), CodexWindow(minutes: 10080, usedPercent: 88, resetsAt: now.addingTimeInterval(259_200))]
        (cs.limitsAt, cs.lastEvent) = (iso.string(from: now.addingTimeInterval(-180)), "2026-11-11T16:00:00Z")
        cs.steps = [SessionStep(id: "c1", tool: "Shell", title: "Shell  make test", state: .done), SessionStep(id: "c2", tool: "Shell", title: "Shell  make test", state: .failed),
                    SessionStep(id: "f1", tool: "Edit", title: "Edit  Parser.swift", state: .done, path: "/a/Parser.swift")]
        let file = URL(fileURLWithPath: "/h/sessions/2026/11/12/rollout-2026-11-12T10-00-00-t1.jsonl")
        let codex = CodexSnapshot(ref: CodexSessionRef(pid: 1, started: now.addingTimeInterval(-768), rollout: file), summary: cs, title: "Fix parser", modified: now.addingTimeInterval(-2))
        func withCodex(_ c: CodexSnapshot, snapshot: ClaudeSessionSnapshot? = nil, status: ClaudeStatus? = nil, waiting: Bool = false, working: Bool = false) -> SessionPresentation {
            make(snapshot: snapshot, status: status, git: nil, waiting: waiting, working: working, extras: SessionExtras(codex: c), now: now)
        }
        let cx = withCodex(codex)
        expect(cx.footerText(now: now), "Codex · gpt-6.1-sol xhigh   Working   Context 4%   7d 88%   12m 48s   \(InspectorFormat.machine)", "a Codex tab's footer")
        expect([cx.provider?.rawValue, cx.title, cx.contextText, cx.codexTokens.map { "\($0.total) \($0.blended)" }, "\(cx.limitsNote)", cx.limitsSource(now: now),
                cx.recent.map(\.title).joined(separator: ", "), cx.updated.map { "\(Int(now.timeIntervalSince($0)))s" }, cx.source?.label, cx.segments(now: now).first?.symbol].map { $0 ?? "nil" }.joined(separator: " | "),
               "Codex | Fix parser | 4% · 30.5k / 475k | 54932 23764 | shown | From Codex's newest request, 3m ago. | Edit  Parser.swift, Shell  make test, Shell  make test | 2s | "
                + "Codex session file (internal format, Codex 0.166.0) | sparkle", "a Codex tab: its own figures; fresh by the file's own time, not its rows'")
        expect("\(cx.cost == nil) \(cx.mainTokens == nil) \(cx.allTokens == nil) \(cx.agents.isEmpty) \(cx.skills.isEmpty) \(cx.plugins.isEmpty) \(cx.servers.isEmpty) "
               + InspectorSection.allCases.filter { !cx.shows($0) }.map(\.rawValue).joined(separator: ","),
               "true true true true true true true subagents,integrations,skills,plugins,mcp", "a Codex tab has no cost, Claude tokens or tools, and hides what Codex does not record")
        // A Claude status document left in the tab (no command end where the shell reports none):
        // it neither wins over the proven Codex nor leaks into it, wherever its words could show.
        let leftover = ClaudeStatus(model: "Opus", contextUsedPercent: 8, costUSD: 1.5, limits: fixture.status.limits)
        expect("\(withCodex(codex, status: leftover) == cx)", "true", "a stale Claude status document beside a proven Codex: Codex, and nothing of Claude's")
        let words = cx.segments(now: now).flatMap { [$0.text, $0.help] } + cx.detailNotes(statusLine: true)
            + [cx.limitsHelp(now: now), cx.contextSource(statusLine: true), cx.elapsedHelp, cx.source?.unsupportedNote ?? ""]
        expect(words.filter { $0.contains("Claude") }.joined(separator: " / "), "", "no word of a Codex tab names Claude")
        expect(cx.detailNotes(statusLine: false).filter { $0.contains("transcript") || $0.contains("Attributed") || $0.contains("advisor") }.joined(separator: " / "), "",
               "a Codex tab's details describe Codex's counts, not a Claude transcript's")
        expect("\(withCodex(codex, snapshot: fixture.snapshot, status: fixture.status, working: true) == make(snapshot: fixture.snapshot, status: fixture.status, git: nil, waiting: false, working: true, now: now))", "true", "a Claude Code session with a Codex in the same job (its plugin): Claude Code")
        // The same where Claude Code's transcript was not found (a config folder elsewhere): its status
        // document still beats its plugin's Codex; with nothing of Claude's, the Codex is shown.
        var plugin = codex
        plugin.ref.besideClaude = true
        expect("\(withCodex(plugin, status: fixture.status) == make(snapshot: nil, status: fixture.status, git: nil, waiting: false, working: false, now: now)) \(withCodex(plugin).provider?.rawValue ?? "nil")",
               "true Codex", "a Claude status document beside a Codex in Claude Code's own job: Claude Code")
        // A turn whose start is older than the process: a Codex killed mid-turn, then resumed into the
        // same file. Not Working; a turn started by this process is, and so is one of unknown time.
        var resumed = codex
        resumed.summary.turnStarted = iso.string(from: now.addingTimeInterval(-900))
        let cutOff = withCodex(resumed).activity
        resumed.summary.turnStarted = iso.string(from: now.addingTimeInterval(-60))
        expect("\(cutOff ?? "nil") \(withCodex(resumed).activity ?? "nil") \(withCodex(codex).activity ?? "nil")", "Idle Working Working",
               "a turn older than the Codex process is not live")
        // Resumed within the same second as the killed one: told apart by the process start's microseconds.
        let second = UInt64(iso.date(from: "2026-11-12T12:00:00Z")?.timeIntervalSince1970 ?? 0)
        expect("\(turnBefore(ClaudeSessions.startDate(seconds: second, microseconds: 900_000), "2026-11-12T12:00:00.100Z")) "
               + "\(turnBefore(ClaudeSessions.startDate(seconds: second, microseconds: 50_000), "2026-11-12T12:00:00.100Z"))", "true false",
               "a process started later in the second than the turn: the turn is an earlier process's")
        // Two windows whose length Codex does not say: each named by its slot, never one name twice.
        var unsaid = codex
        unsaid.summary.limits = [CodexWindow(minutes: nil, usedPercent: 12, resetsAt: nil, slot: "primary"), CodexWindow(minutes: nil, usedPercent: 88, resetsAt: nil, slot: "secondary")]
        let us = withCodex(unsaid)
        expect((us.segments(now: now).first { $0.kind == .limits }?.text ?? "nil") + " | " + us.planRows.map(\.label).joined(separator: ", "), "Primary 12% · Secondary 88% | Primary limit, Secondary limit",
               "windows of no stated length are told apart by their slot")
        // Codex writes a turn's start only once it has begun; the terminal's own report says Working
        // sooner. Waiting for approval beats a running turn. Only the five newest steps, newest first.
        var six = codex
        six.summary.busy = false
        six.summary.steps = (1...6).map { SessionStep(id: "s\($0)", tool: "Shell", title: "Shell  step \($0)", state: .done) }
        expect("\(withCodex(six, working: true).activity ?? "nil") | \(withCodex(six).recent.map(\.title).joined(separator: ", ")) | \(withCodex(codex, waiting: true).activity ?? "nil")",
               "Working | Shell  step 6, Shell  step 5, Shell  step 4, Shell  step 3, Shell  step 2 | Waiting for input",
               "a Codex working by the terminal's report, its five newest steps, and waiting over a running turn")
        var starting = codex
        (starting.ref.rollout, starting.summary, starting.title, starting.modified) = (nil, CodexSummary(), nil, nil)
        let st = withCodex(starting)
        expect([st.footerText(now: now), st.sessionNote, "\(st.limitsNote) \(st.contextPercent == nil) \(st.transcriptRead)"].map { $0 ?? "nil" }.joined(separator: " | "),
               "Codex   Starting   Context —   12m 48s   \(InspectorFormat.machine) | No session file yet: Codex writes it with the first message. | notReported true false",
               "a Codex with no session file yet is starting, with nothing reported")
        expect("\(withCodex(starting, status: fixture.status) == make(snapshot: nil, status: fixture.status, git: nil, waiting: false, working: false, now: now))", "true",
               "a Claude status document beats a Codex not proven by its file")
        var several = starting, subagent = starting
        several.ref.ambiguous = true
        subagent.ref.withheld = true
        var unreadable = starting
        unreadable.ref.unreadable = true
        expect([withCodex(several), withCodex(subagent), withCodex(unreadable)].map { "\($0.title) \($0.activity ?? "nil") \($0.sessionNote ?? "nil")" }.joined(separator: " | "),
               "Codex · several sessions nil This Codex writes several sessions of its own; none is shown rather than the wrong one. | "
                + "Codex nil The only session file this Codex writes is a subagent thread's, so its figures are not shown here. | "
                + "Codex nil This Codex's session file does not start with its description (its first row is over 8 MB, or not one), so whose session it is cannot be told and its figures are not shown.",
               "several session files, only a subagent's, or one that cannot be read: said so, and not taken for starting")
        expect("\(withCodex(unreadable, status: fixture.status) == make(snapshot: nil, status: fixture.status, git: nil, waiting: false, working: false, now: now))", "true",
               "a Claude status document beats a Codex whose file cannot be read")
        var forced = st
        forced.limitsNote = .needsSetup
        expect("\(forced.limitsGap?.offersSetup ?? true)", "false", "only Claude Code is offered Claude Code's setup step")
        var later = cs
        (later.busy, later.limits, later.limitsAt) = (false, [CodexWindow(minutes: 10080, usedPercent: 88, resetsAt: now.addingTimeInterval(-60))], iso.string(from: now.addingTimeInterval(-7_300)))
        var aged = codex
        aged.summary = later
        let over5 = withCodex(aged)
        expect("\(over5.activity ?? "nil") \(over5.limitsNote) \(over5.limits.count) \(over5.limitsCached) \(over5.limitsGap?.text ?? "nil")",
               "Idle reset 0 false The plan window has just reset. Codex reports the new figures with its next reply.", "Codex's windows all past their reset")
        later.limits[0].resetsAt = nil
        aged.summary = later
        expect(withCodex(aged).segments(now: now).first { $0.kind == .limits }?.text, "7d 88% · 2h ago", "a Codex reading an hour old or more carries its age in the footer")
        later.limits = []
        (later.total, later.last) = (nil, nil)
        aged.summary = later
        let none = withCodex(aged, waiting: true)
        expect("\(none.activity ?? "nil") \(none.limitsNote) \(none.contextText) \(none.codexTokens == nil)", "Waiting for input notReported — true", "a Codex count without figures: not reported, not 0")
        expect(([300, 10080, 1440, 90, 120, nil].map { SessionPresentation.limitLabel(minutes: $0) } + [limitLabel(minutes: nil, slot: "primary"), limitLabel(minutes: 300, slot: "secondary")]).joined(separator: ", "),
               "5h limit, 7d limit, 1d limit, 90m limit, 2h limit, Plan limit, Primary limit, 5h limit", "windows named by their length, else by their slot")

        // A remote status frame (rule 4): below anything proven on this Mac, above a Codex not proven by its file.
        let frameStatus = ClaudeStatus(model: "Opus", contextUsedPercent: 42, costUSD: 1.25, sessionName: "fix-login", contextWindowSize: 200_000,
                                       limits: [ClaudeStatus.Limit(name: "Weekly", usedPercent: 98, resetsAt: now.addingTimeInterval(86_400))])
        // `local`: a local tab (its folder and Git known) where an ssh was typed by hand.
        func forwarded(snapshot: ClaudeSessionSnapshot? = nil, status: ClaudeStatus? = nil, codex: CodexSnapshot? = nil, host: String? = "ubuntu-atlas", working: Bool = false,
                       local: Bool = false) -> SessionPresentation {
            make(snapshot: snapshot, status: status, git: local ? fixture.git : nil, waiting: false, working: working, folder: local ? "~/demo" : nil, remoteHost: host,
                 extras: SessionExtras(codex: codex, remoteStatus: frameStatus, remoteHost: host, remoteAt: now.addingTimeInterval(-120)), now: now)
        }
        let rf = forwarded(working: true)
        expect(rf.footerText(now: now), "Claude · Opus   Working   Context 42%   7d 98%   ubuntu-atlas", "a remote frame's footer: its figures and the host")
        expect([rf.title, rf.source?.label, rf.contextText, rf.cost.map { "\($0)" }, rf.updated.map { InspectorFormat.age(now.timeIntervalSince($0)) },
                "\(rf.limitsNote) \(rf.limitsCached) \(rf.transcriptRead) \(rf.mainTokens == nil)"].map { $0 ?? "nil" }.joined(separator: " | "),
               "fix-login | Claude Code on ubuntu-atlas (forwarded) | 42% · 84k / 200k | 1.25 | 2m ago | shown false false true",
               "a remote frame fills the status line's figures; its source names the host, its age is when it arrived")
        expect(InspectorSection.allCases.filter { !rf.shows($0) }.map(\.rawValue).joined(separator: ",") + " | " + (rf.unsupportedNote(in: [.steps]) ?? "nil"),
               "steps,subagents,integrations,skills,plugins,mcp | Forwarded from Claude Code on ubuntu-atlas by the Termspace plugin there: model, context, cost and plan limits. "
                + "Its steps, subagents, tokens, skills, plugins and MCP servers stay in its transcript there.", "what the transcript alone holds is not forwarded, and the note says so")
        expect([rf.contextSource(statusLine: false), rf.segments(now: now).first { $0.kind == .model }?.help ?? "nil", rf.limitsHelp(now: now)].joined(separator: " | "),
               "Percentage from Claude Code's status line on ubuntu-atlas, forwarded by the Termspace plugin there. | Claude Code, Opus, on ubuntu-atlas, forwarded by the Termspace plugin there. Opens the session; the model is not changed. | "
                + "Your plan's usage windows for the account Claude Code on ubuntu-atlas is signed in with; not this session's context. 7d limit resets \(InspectorFormat.clock(now.addingTimeInterval(86_400), now: now)).",
               "the context, model and limits texts say the figures come from the host")
        expect(rf.detailNotes(statusLine: false).first, "Model, context, cost and plan limits: Claude Code's status line on ubuntu-atlas, forwarded through the terminal by the Termspace plugin there.",
               "Details names the forwarded source, not a transcript reader")
        expect([forwarded(status: fixture.status) == make(snapshot: nil, status: fixture.status, git: nil, waiting: false, working: false, remoteHost: "ubuntu-atlas", now: now),
                forwarded(snapshot: fixture.snapshot) == make(snapshot: fixture.snapshot, status: nil, git: nil, waiting: false, working: false, remoteHost: "ubuntu-atlas", now: now),
                forwarded(codex: codex, host: nil) == withCodex(codex)].map { "\($0)" }.joined(separator: " "), "true true true",
               "a local status document, a local transcript and a proven Codex each outrank a frame, and nothing of the frame is merged in")
        let overStarting = forwarded(codex: starting, host: nil)
        expect("\(overStarting.provider?.rawValue ?? "nil") | \(overStarting.source?.label ?? "nil") | \(overStarting.machine) \(overStarting.remote)",
               "Claude Code | Claude Code on remote host (forwarded) | remote host true", "a frame outranks a Codex with no file; an unknown host is \"remote host\"")
        // No frame for half an hour during a turn (a Claude Code there killed inside the running ssh): stale. The
        // footer drops the figures, the inspector keeps them labelled; a new frame makes them current.
        func framed(_ age: TimeInterval, working: Bool = true, waiting: Bool = false) -> SessionPresentation {
            make(snapshot: nil, status: nil, git: nil, waiting: waiting, working: working, remoteHost: "ubuntu-atlas",
                 extras: SessionExtras(remoteStatus: frameStatus, remoteHost: "ubuntu-atlas", remoteAt: now.addingTimeInterval(-age)), now: now)
        }
        let aging = [framed(29 * 60 + 59), framed(30 * 60 + 1), framed(5)]
        expect(aging.map { "\($0.forwardedState) \($0.footerText(now: now)) \($0.contextPercent ?? -1) \($0.staleNote(now: now) ?? "nil")" }.joined(separator: " | "),
               "available Claude · Opus   Working   Context 42%   7d 98%   ubuntu-atlas 42 nil | "
                + "stale ubuntu-atlas 42 Stale: Claude Code on ubuntu-atlas last reported 30m ago. It may have ended without saying so (killed, or the connection lost); these are its last figures. | "
                + "available Claude · Opus   Working   Context 42%   7d 98%   ubuntu-atlas 42 nil",
               "a remote status with no frame for 30 minutes is stale, and current again with a new frame")
        expect([framed(31 * 60, working: false), framed(31 * 60, waiting: true), framed(4 * 3600 + 1, working: false), framed(4 * 3600 - 1, waiting: true)]
                .map { "\($0.forwardedState)" }.joined(separator: " "), "available available stale available",
               "an idle session, or one with a notification not yet seen, goes stale only after 4 hours: it runs no tools to send frames")
        let byHand = forwarded(host: nil, local: true)
        expect(([byHand.footerText(now: now)] + [byHand, forwarded(status: fixture.status, host: nil, local: true), forwarded(codex: codex, host: nil, local: true)]
                .map { "\($0.machine == InspectorFormat.machine ? "Mac" : $0.machine) \($0.remote) \($0.gitKnown) \($0.branch ?? "nil") \($0.folder ?? "nil")" }).joined(separator: " | "),
               "Claude · Opus   Idle   Context 42%   7d 98%   remote host | remote host true false nil nil | Mac false true feat/session-ui ~/demo | Mac false true feat/session-ui ~/demo",
               "an ssh typed by hand in a local tab: the frame shows as the remote host's, without this Mac's folder or branch; a local source keeps them")
        // The Usage card, in the style of Claude's own Usage screen: what fills the context.
        let utc = TimeZone(identifier: "UTC")!
        func parts(_ c: ContextSplit?) -> String? {
            c.map { $0.parts.map { "\($0.kind.rawValue) \($0.estimated ? "≈" : "")\($0.tokens)\($0.share.map { String(format: " %.3f", $0) } ?? "")" }.joined(separator: ", ") }
        }
        expect(parts(p.contextSplit), "messages 48000 0.240, memory ≈8131 0.041, skills ≈7154 0.036, mcp ≈2657 0.013, system ≈8058 0.040, free 126000 0.630", "the brief's context, split")
        expect(p.contextSplit?.parts.map { ContextSplit.title($0.kind) + " " + ContextSplit.text($0) }.joined(separator: ", "),
               "Messages 48k 24.0%, Memory files ≈8.1k 4.1%, Skills ≈7.2k 3.6%, MCP server instructions ≈2.7k 1.3%, System prompt and tools ≈8.1k 4.0%, Free space 126k 63.0%", "the legend")
        expect(parts(.make(used: 3012, size: nil, start: 1060, memoryChars: 540, skillsChars: 270, mcpChars: 135)), "messages 1952, memory ≈200, skills ≈100, mcp ≈50, system ≈710",
               "no window size: the parts, no free space and no shares")
        expect(parts(.make(used: 500, size: 1000, start: 1060, memoryChars: 540, skillsChars: 270, mcpChars: 135)),
               "messages 0 0.000, memory ≈200 0.200, skills ≈100 0.100, mcp ≈50 0.050, system ≈150 0.150, free 500 0.500", "a context below its start: no messages, never fewer")
        expect(parts(.make(used: 250, size: nil, start: 1060, memoryChars: 540, skillsChars: 270, mcpChars: 135)), "messages 0, memory ≈200, skills ≈50, mcp ≈0, system ≈0",
               "the estimates never come to more than the start")
        expect(parts(.make(used: 3012, size: 10_000, start: 1060)), "messages 1952 0.195, start 1060 0.106, free 6988 0.699", "no attachment text: the start is exact")
        expect(parts(.make(used: 30_500, size: 475_000, fraction: 0.04)), "used 30500 0.040, free 444500 0.960", "no transcript: one used share, the source's own")
        // A status line's 8 % beside a reply of 74k (one read before the other): the parts fill the header's 8 %.
        expect(parts(.make(used: 74_000, size: 200_000, fraction: 0.08, start: 26_000)), "messages 48000 0.052, start 26000 0.028, free 126000 0.920", "the parts fill the reported percentage")
        expect(parts(.make(used: 0, size: 1000, fraction: 0.08, start: 50)), "messages 0 0.000, start 0 0.000, free 1000 1.000", "nothing used: no share of 0 / 0")
        var compacted = fixture.snapshot
        compacted.summary.startContext = nil
        func filled(_ snapshot: ClaudeSessionSnapshot) -> String {
            let x = make(snapshot: snapshot, status: ClaudeStatus(contextUsedPercent: 8, contextWindowSize: 200_000), git: nil, waiting: false, working: false, now: now)
            return "\(x.contextPercent ?? -1) " + String(format: "%.3f", x.contextSplit?.parts.filter { $0.kind != .free }.reduce(0) { $0 + ($1.share ?? 0) } ?? -1)
        }
        expect(filled(fixture.snapshot) + " | " + filled(compacted), "8 0.080 | 8 0.080", "a status line of another moment than the transcript: the bar fills the header's percentage, before and after a compaction")
        expect(parts(.make(used: 900, size: 500)) ?? "nil","used 900 1.800, free 0 0.000", "more used than the window holds: no free space below 0")
        expect([parts(.make(used: nil, size: 100)), parts(.make(used: 10, size: 0))].map { $0 ?? "nil" }.joined(separator: " | "), "nil | used 10", "nothing used reported; a window of 0 is not reported")
        expect([parts(fromCache.contextSplit), parts(make(snapshot: nil, status: fixture.status, git: nil, waiting: false, working: false, now: now).contextSplit), parts(empty.contextSplit), parts(cx.contextSplit)].map { $0 ?? "nil" }.joined(separator: " | "),
               "messages 48000, memory ≈8131, skills ≈7154, mcp ≈2657, system ≈8058 | used 74000 0.370, free 126000 0.630 | nil | used 30500 0.040, free 444500 0.960",
               "the split by source: a transcript without a window size, a status line alone, nothing yet, Codex")
        // A percentage without the window's size: the parts share it; with no token counts either, the bar shows it alone.
        expect(parts(.make(used: 3012, size: nil, fraction: 0.23, start: 1060)), "messages 1952 0.149, start 1060 0.081", "a percentage without the window's size: the parts share it")
        let percentOnly = make(snapshot: nil, status: ClaudeStatus(contextUsedPercent: 23), git: nil, waiting: false, working: false, now: now)
        func drawn(_ split: ContextSplit?, _ fraction: Double?) -> String { ContextSplit.barParts(split, fraction: fraction).map { "\($0.kind.rawValue) \($0.share.map { String(format: "%.2f", $0) } ?? "-")" }.joined(separator: ", ") }
        expect([drawn(percentOnly.contextSplit, percentOnly.contextFraction), drawn(.make(used: 500, size: 1000, start: 1060, memoryChars: 540), nil), drawn(nil, 0), drawn(nil, nil),
                drawn(.make(used: 0, size: nil, fraction: 0.23, start: 0), 0.23), drawn(.make(used: 3012, size: nil, fraction: 0, start: 1060), 0)].joined(separator: " | "),
               "used 0.23 | memory 0.20, system 0.30 |  |  | used 0.23 | ",
               "the bar: a percentage alone as one part; no free space or empty parts; nothing for 0 % or nothing; a reply of 0 under a percentage; 0 % over a reply")
        expect([p, fromCache, percentOnly, empty].map(\.contextCaption).joined(separator: " | "),
               "74k of 200k tokens | 74k tokens; the window's size is not reported | A percentage only: no token counts are reported. | Not reported yet (it comes with the first reply).",
               "the caption under the bar, per source")
        // After a compaction its summary is in the start, where the first prompt was.
        var afterCompaction = fixture.snapshot
        afterCompaction.summary.compacted = true
        let summarised = make(snapshot: afterCompaction, status: nil, git: nil, waiting: false, working: false, now: now).contextSplit?.compacted ?? false
        expect(["\(summarised) \(p.contextSplit?.compacted ?? true)", ContextSplit.title(.system, compacted: summarised), ContextSplit.help(.system, compacted: summarised), ContextSplit.help(.start, compacted: summarised)].joined(separator: " | "),
               "true false | Compaction summary and tools | The rest of what the first reply after the compaction sent: the system prompt, tool definitions and the compaction summary "
                + "(an estimate, as the parts above are). | What the first reply after the compaction sent: the system prompt, tools, memory files, the skills list and the compaction summary.",
               "after a compaction the start's texts name its summary")
        // Plan usage: the bars' rows and one tone rule with the footer.
        func rows(_ x: SessionPresentation) -> String { x.planRows.map { "\($0.group)|\($0.label) \($0.percent) \($0.tone) \($0.window.map { Int($0) } ?? -1)" }.joined(separator: "; ") }
        expect(rows(p), "Plan usage|Current session 26 plain 18000; Weekly limits|All models 48 plain 604800", "Claude Code's plan rows")
        var otherTool5h = p
        otherTool5h.provider = .codex
        expect(rows(cx) + " | " + rows(otherTool5h), "Plan usage|7d limit 88 warning 604800 | Plan usage|5h limit 26 plain 18000; Plan usage|7d limit 48 plain 604800",
               "another tool's rows keep their own names")
        expect([74, 75, 89, 90].map { "\(limitTone($0))" }.joined(separator: " "), "plain warning warning danger", "the tone rule")
        expect(["5h limit", "7d limit", "90m limit", "Plan limit", "Fable only", "0h limit", "h limit", "5x limit"].map { windowLength($0).map { "\(Int($0))" } ?? "nil" }.joined(separator: " "),
               "18000 604800 5400 nil nil nil nil nil", "a window's length from its name")
        var scoped = fixture.snapshot
        scoped.cachedLimits = CachedLimits(limits: [ClaudeStatus.Limit(name: "Weekly", usedPercent: 98.7, resetsAt: now.addingTimeInterval(400_000))], fetched: now.addingTimeInterval(-200),
                                           scoped: [ClaudeStatus.Limit(name: "Fable", usedPercent: 32.9, resetsAt: now.addingTimeInterval(400_000)), ClaudeStatus.Limit(name: "Old", usedPercent: 50, resetsAt: now.addingTimeInterval(-5))])
        let perModel = make(snapshot: scoped, status: nil, git: nil, waiting: false, working: false, now: now)
        expect(rows(perModel) + " | " + (perModel.segments(now: now).first { $0.kind == .limits }.map { "\($0.text) \($0.tone)" } ?? "nil"), "Weekly limits|All models 98 danger 604800; Weekly limits|Fable only 32 plain 604800 | 7d 98% danger",
               "a model's own weekly limit beside the plan's, one past its reset over, and the footer as before")
        expect("\(make(snapshot: scoped, status: fixture.status, git: nil, waiting: false, working: false, now: now).modelLimits.count) \(make(snapshot: scoped, status: silent, git: nil, waiting: false, working: false, now: now).modelLimits.count)",
               "0 0", "a model's cached limit only where the cached windows are shown")
        scoped.cachedLimits?.limits[0].resetsAt = now.addingTimeInterval(-5)
        expect("\(make(snapshot: scoped, status: nil, git: nil, waiting: false, working: false, now: now).modelLimits.count)", "0", "a model's limit is never shown alone")
        // The heads-up: from the pace since the window began. Thursday 12 November, 01:15 UTC.
        func pace(_ percent: Int, resets: Double, window: Double? = 604_800, reading: Double = 0) -> String {
            projection(percent: percent, resetsAt: now.addingTimeInterval(resets), window: window, reading: now.addingTimeInterval(reading), now: now, zone: utc) ?? "nil"
        }
        let day = 86_400.0, week = 604_800.0
        expect(pace(50, resets: 3 * 3600, window: 18_000), "At this pace you'll run out today around 03:15, before the 04:15 reset.", "a 5-hour window running out today")
        expect(pace(45, resets: 3 * 3600, window: 18_000), "At this pace you'll run out today around 03:30, before the 04:15 reset.", "today's time down to the quarter hour (03:41:40)")
        // Down, never up past the reset or midnight, and never before now: an end at 02:55:28 before a 02:59:59 reset, one at 23:53,
        // and an old reading's end at 01:20 seen at 01:17.
        expect([pace(66, resets: 6299, window: 18_000), pace(50, resets: 523_320),
                projection(percent: 50, resetsAt: now.addingTimeInterval(3 * 3600), window: 18_000, reading: now.addingTimeInterval(-3450), now: now.addingTimeInterval(120), zone: utc) ?? "nil"].joined(separator: " / "),
               "At this pace you'll run out today around 02:45, before the 02:59 reset. / At this pace you'll run out today around 23:45, before Wednesday's reset. / "
                + "At this pace you'll run out today around 01:17, before the 04:15 reset.", "the heads-up's time rounded down and clamped to now")
        expect([42, 40, 34, 30].map { pace($0, resets: 6 * day) }.joined(separator: " / "),
               "At this pace you'll run out tomorrow morning, before Wednesday's reset. / At this pace you'll run out tomorrow afternoon, before Wednesday's reset. / "
                + "At this pace you'll run out tomorrow evening, before Wednesday's reset. / At this pace you'll run out Saturday morning, before Wednesday's reset.", "the day words")
        expect(pace(80, resets: day + 20 * 3600), "At this pace you'll run out tomorrow morning, before the 21:15 reset.", "an end on the reset's own day")
        expect([dayPart(11), dayPart(12), dayPart(17), dayPart(18)].joined(separator: " "), "morning afternoon afternoon evening", "parts of the day")
        expect([pace(9, resets: week - 36_000), pace(10, resets: week - 36_000)].joined(separator: " / "), "nil / At this pace you'll run out Sunday evening, before Wednesday's reset.", "from 10 % used")
        expect([pace(50, resets: week - 3540), pace(50, resets: week - 3660), pace(50, resets: 18_000 - 840, window: 18_000), pace(50, resets: 18_000 - 1800, window: 18_000)].map { $0 == "nil" ? "off" : "on" }.joined(separator: " "),
               "off on off on", "an hour of a week, a quarter of an hour of five hours")
        expect([pace(100, resets: day), pace(99, resets: 6 * day), pace(20, resets: 3 * 3600, window: 18_000), pace(50, resets: 3 * 3600, window: nil), pace(50, resets: 8 * day), pace(50, resets: -3600)]
                .map { $0 == "nil" ? "off" : "on" }.joined(separator: " "), "off on off off off off", "used up, lasting to the reset, no window length, a window not begun or over")
        expect(pace(50, resets: 3 * 3600, window: 18_000, reading: -3600), "nil", "a reading an hour old: the pace as it was then, whose end is past")
        expect([p.headsUp(now: now, zone: utc), perModel.headsUp(now: now, zone: utc), cx.headsUp(now: now, zone: utc)].map { $0.joined(separator: " / ") }.joined(separator: " | "),
               "At this pace you'll run out Sunday morning, before Monday's reset. | At this pace you'll run out today around 02:15, before Monday's reset. | "
                + "At this pace you'll run out today around 14:15, before Sunday's reset.", "the heads-up per source, cached figures from when they were read")
        var two = p
        two.limits = [Limit(label: "5h limit", percent: 50, resetsAt: now.addingTimeInterval(3 * 3600)), Limit(label: "7d limit", percent: 30, resetsAt: now.addingTimeInterval(6 * day))]
        expect(two.headsUp(now: now, zone: utc).joined(separator: " / "), "All models: at this pace you'll run out Saturday morning, before Wednesday's reset. / "
               + "Current session: at this pace you'll run out today around 03:15, before the 04:15 reset.", "two windows: the weekly one first, each named")
        // Claude Code's OpenTelemetry counters: beside the transcript's figures, never in their place.
        var counted = TelemetryUsage()
        counted.add(OTLPMetrics.points(TelemetryUsage.sampleExport(session: "s1"))?.points ?? [])
        let skillPoints = ["session.id": "s1", "query_source": "subagent", "agent.name": "general-purpose", "skill.name": "third-party", "type": "output"]
        counted.add(OTLPMetrics.points(TelemetryUsage.export([(TelemetryPoint.Metric.tokens.rawValue, skillPoints, 1000)], start: 1_794_463_686_067_000_000, end: 1_794_463_686_119_000_000))?.points ?? [])
        func told(_ state: TelemetryState?, _ usage: TelemetryUsage? = counted, snapshot: ClaudeSessionSnapshot? = fixture.snapshot, status: ClaudeStatus? = fixture.status, codex: CodexSnapshot? = nil,
                  frame: ClaudeStatus? = nil) -> SessionPresentation {
            make(snapshot: snapshot, status: status, git: nil, waiting: false, working: false,
                 extras: SessionExtras(codex: codex, remoteStatus: frame, telemetry: usage, telemetryState: state), now: now)
        }
        let on = told(TelemetryState(availability: .available))
        expect([on.telemetryHeadline(now: now, zone: utc), on.mainTokens.map { InspectorFormat.tokens($0.total) }, on.sourceText,
                on.telemetryRows.map { "\($0.indented ? "  " : "")\($0.title) \($0.value)" }.joined(separator: ", ")].map { $0 ?? "nil" }.joined(separator: " | "),
               "Telemetry since 06:07 · 39.5k | 128.6k | session transcript · telemetry | Main 38.5k · $0.01, Subagents 1k,   general-purpose 1k, Cost $0.01",
               "telemetry beside the transcript: its own total, the transcript's unchanged")
        expect([on.telemetryBuckets, on.detailNotes(statusLine: true).last].map { $0 ?? "nil" }.joined(separator: " | "), "Hidden skill (third-party) 1k · Agent general-purpose 1k | Hidden skill (third-party) 1k · Agent general-purpose 1k",
               "Details lists telemetry's buckets, hidden names as hidden")
        expect("\(p.detailNotes(statusLine: true).count) \(on.detailNotes(statusLine: true).count) \(p.sourceText ?? "nil")", "4 6 session transcript", "without telemetry the notes are as before")
        expect([told(nil), told(TelemetryState(availability: .notReported), nil), told(TelemetryState(availability: .disabled, place: "managed settings"), nil),
                told(TelemetryState(availability: .disconnected), nil)].map { "\($0.telemetryHeadline(now: now) ?? "nil") \($0.telemetryNote ?? "nil")" }.joined(separator: " | "),
               "nil nil | nil Telemetry: nothing received from this session yet. Claude Code sends its counters within seconds of a request; if none come, it was started before telemetry was switched on, or its own settings send them elsewhere. | "
                + "nil Telemetry: left alone. Claude Code telemetry is already set up in managed settings. | nil Telemetry: the local receiver could not start.", "what telemetry says without figures")
        expect([told(TelemetryState(availability: .notReported), snapshot: nil), told(TelemetryState(availability: .available), snapshot: nil, codex: codex),
                told(TelemetryState(availability: .available), snapshot: nil, status: nil, frame: ClaudeStatus(model: "Opus"))].map { "\($0.provider?.rawValue ?? "nil") \($0.telemetryState == nil && $0.telemetry == nil)" }.joined(separator: " "),
               "Claude Code true Codex true Claude Code true", "no transcript (a status line alone, a Codex, a remote frame): telemetry says nothing")
        expect("\(told(TelemetryState(availability: .notReported)).telemetry == nil)", "true", "figures only with the available state")
        expect(told(TelemetryState(availability: .disabled, place: "~/.claude/settings.json", unchecked: true), nil).telemetryNote,
               "Telemetry: left alone. ~/.claude/settings.json could not be read to check whether it sets up Claude Code telemetry.", "a settings file that could not be read is named as such")
        // The transcript and telemetry stop at different times: each age is its own.
        let afterPoints = Date(timeIntervalSince1970: 1_794_463_686.119 + 30)
        expect("\(on.detailsHeader(now: afterPoints)) | \(p.detailsHeader(now: afterPoints))",
               "Source: session transcript · telemetry · Updated 4h ago (telemetry 30s ago) | Source: session transcript · Updated 4h ago", "Details' header: the transcript's age, then telemetry's own")
        // Formats
        expect(InspectorFormat.tokens(128_600), "128.6k", "tokens"); expect(InspectorFormat.tokens(74_000), "74k", "tokens")
        expect(InspectorFormat.tokens(99_960), "100k", "tokens"); expect(InspectorFormat.tokens(1_240_000), "1.24M", "tokens")
        expect(InspectorFormat.tokens(312_400), "312.4k", "tokens"); expect(InspectorFormat.tokens(999_960), "1M", "tokens")
        expect(InspectorFormat.tokens(999_600_000), "1B", "tokens"); expect(InspectorFormat.tokens(980), "980", "tokens")
        expect(InspectorFormat.model("claude-opus-5-5[1m]"), "Opus 5.5", "model"); expect(InspectorFormat.model("claude-3-5-sonnet-20241022"), "Sonnet 3.5", "model")
        expect(InspectorFormat.model("gpt-6.1-sol"), "gpt-6.1-sol", "model"); expect(InspectorFormat.model(""), nil, "model")
        expect(InspectorFormat.duration(768), "12m 48s", "duration"); expect(InspectorFormat.duration(4320), "1h 12m", "duration")
        expect(InspectorFormat.age(40), "40s ago", "age"); expect(InspectorFormat.age(360), "6m ago", "age"); expect(InspectorFormat.age(1), "now", "age")
        expect(InspectorFormat.duration(.infinity), "—", "an endless duration does not stop the app"); expect(InspectorFormat.age(.nan), "—", "a time that is no number")
        expect(InspectorFormat.duration(-.infinity), "—", "minus infinity"); expect(InspectorFormat.duration(1e300), "\(Int(1e12) / 3600)h \(Int(1e12) % 3600 / 60)m", "a huge duration is capped")
        expect("\(InspectorFormat.percent(0.379))", "37", "percent rounds down"); expect("\(InspectorFormat.percent(7))", "100", "percent")
        expect(InspectorFormat.clock(now.addingTimeInterval(6_300), now: now, zone: utc), "03:00", "a reset today")
        expect(InspectorFormat.clock(now.addingTimeInterval(344_700), now: now, zone: utc), "Mon 01:00", "a reset this week")
        expect(InspectorFormat.clock(now.addingTimeInterval(9 * 86_400), now: now, zone: utc), "21 Nov", "a reset further off")
        expect(InspectorFormat.date("2026-11-12T01:15:00.123Z").map { "\(Int($0.timeIntervalSince1970))" }, "1794446100", "transcript time")
        expect(InspectorFormat.date("2026-11-12T01:15:00Z").map { "\(Int($0.timeIntervalSince1970))" }, "1794446100", "transcript time")
        // The diff
        let diff = DiffModel.rows("diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -42,3 +42,4 @@ struct X {\n a\n-b\n+c\n+d\n\\ No newline at end of file\n e\n@@ -1 +1 @@\n-x\n+y\n")
        let shown = diff.rows.map { "\($0.kind) \($0.old.map(String.init) ?? "_") \($0.new.map(String.init) ?? "_") \($0.text)" }
        expect(shown.joined(separator: " | "), "hunk _ _ @@ -42,3 +42,4 @@ struct X { | context 42 42 a | removed 43 _ b | added _ 43 c | added _ 44 d | "
               + "note _ _ \\ No newline at end of file | context 44 45 e | hunk _ _ @@ -1 +1 @@ | removed 1 _ x | added _ 1 y", "diff rows")
        expect(diff.hunks.map(String.init).joined(separator: ","), "0,7", "hunks")
        let crlf = DiffModel.rows("@@ -1,2 +1,2 @@\r\n a\r\n-b\r\n+c\r\n")
        expect(crlf.rows.map { "\($0.kind) \($0.old.map(String.init) ?? "_") \($0.new.map(String.init) ?? "_") \($0.text)" }.joined(separator: " | "),
               "hunk _ _ @@ -1,2 +1,2 @@ | context 1 1 a | removed 2 _ b | added _ 2 c", "a CRLF file's diff splits by line")
        let combined = DiffModel.rows("diff --cc c.txt\n@@@ -1,2 -1,2 +1,3 @@@\n  a\n+ b\n -c\n")
        expect(combined.rows.map { "\($0.kind) \($0.old.map(String.init) ?? "_") \($0.text)" }.joined(separator: " | "), "hunk _ @@@ -1,2 -1,2 +1,3 @@@ | context _ a | added _ b | removed _ c",
               "a conflict's combined diff has no line numbers")
        let binary = DiffModel.rows("diff --git a/i.png b/i.png\nnew file mode 100644\nBinary files /dev/null and b/i.png differ\n")
        expect(binary.rows.map(\.text).joined(separator: " | "), "new file mode 100644 | Binary files /dev/null and b/i.png differ", "a binary file's metadata")
        expect("\(DiffModel.rows(String(repeating: "@@ -1 +1 @@\n x\n", count: 10), limit: 5).more)", "true", "a long diff stops at its limit")
        return failed
    }

    /// The design brief's sample session (docs/Termspace-Session-UI/Demo-Session-State.json) in
    /// the app's own records. For the self-test and its "Design preview" pictures only; never
    /// shown for a real tab.
    static func preview(now: Date) -> (snapshot: ClaudeSessionSnapshot, status: ClaudeStatus, git: GitStatus) {
        func iso(_ ago: Double) -> String {
            let f = ISO8601DateFormatter()
            return f.string(from: now.addingTimeInterval(-ago))
        }
        var s = SessionSummary()
        s.title = "Claude Code"
        s.model = "claude-opus"
        s.ultracode = true
        s.lastEvent = iso(2)
        s.contextTokens = 74_000
        // The phone's own session (2026-11-12): what memory, skills and MCP instructions came to in characters.
        (s.startContext, s.startMemoryChars, s.startSkillsChars, s.startMCPChars) = (26_000, 21_953, 19_316, 7_175)
        s.byModel = ["claude-opus": TokenUsage(input: 9_900, output: 24_200, cacheRead: 84_300, cacheWrite: 10_200)]
        s.tasks = [SessionTask(id: "step-1", subject: "Inspect code", status: .completed), SessionTask(id: "step-2", subject: "Implement UI", status: .completed),
                   SessionTask(id: "step-3", subject: "Run tests", activeForm: "Run tests", status: .inProgress),
                   SessionTask(id: "step-4", subject: "Review changes", status: .pending)]
        s.steps = [SessionStep(id: "t1", tool: "Bash", title: "Bash  Run tests", state: .running)]
        s.skillsUsed = ["swiftui-layout": 1, "ui-testing": 1]
        s.bySkill = ["swiftui-layout": 24_100]
        s.byServer = ["github": 4_100]
        s.skillsAvailable = ["swiftui-layout", "ui-testing", "native-ui:inspector", "native-ui:tokens", "test-tools:snapshot", "test-tools:flaky", "git-review", "release-notes"]
        s.mcp = ["github": MCPServerInfo(key: "github", name: "GitHub", tools: 24, calls: 3, lastCall: iso(40)),
                 "playwright": MCPServerInfo(key: "playwright", name: "Playwright", tools: 22, calls: 2, lastCall: iso(120)),
                 "context7": MCPServerInfo(key: "context7", name: "Context7", tools: 2, calls: 1, lastCall: iso(360))]
        let ref = ClaudeSessionRef(pid: 0, sessionID: "demo-session-main", directory: "/demo/example-project", name: nil, state: "busy",
                                   transcript: URL(fileURLWithPath: "/dev/null"), started: now.addingTimeInterval(-768))
        var snapshot = ClaudeSessionSnapshot(ref: ref, summary: s)
        snapshot.subagents = [SubagentInfo(id: "demo-tester", type: "Tester", description: "Run the interaction tests", model: nil, finished: false,
                                           usage: TokenUsage(input: 26_000), started: now.addingTimeInterval(-120), updated: now.addingTimeInterval(-4)),
                              SubagentInfo(id: "demo-explorer", type: "Explorer", description: "Map the inspector code", model: nil, finished: true,
                                           usage: TokenUsage(input: 7_600), started: now.addingTimeInterval(-600))]
        snapshot.subagentUsage = ["claude-haiku": TokenUsage(input: 33_600)]
        let status = ClaudeStatus(model: "Opus", contextUsedPercent: 37, contextWindowSize: 200_000,
                                  limits: [ClaudeStatus.Limit(name: "5-hour window", usedPercent: 26, resetsAt: now.addingTimeInterval(6_300)),
                                           ClaudeStatus.Limit(name: "Weekly", usedPercent: 48, resetsAt: now.addingTimeInterval(345_600))])
        let git = GitStatus(root: "/demo/example-project", branch: "feat/session-ui", commit: "a1b2c3d", upstream: "origin/feat/session-ui",
                            files: [GitFile(path: "Sources/StatusBarView.swift", area: .staged, code: "M", added: 24, removed: 8),
                                    GitFile(path: "Sources/SessionInspectorView.swift", area: .unstaged, code: "M", added: 54, removed: 6),
                                    GitFile(path: "Sources/SessionStore.swift", area: .unstaged, code: "M", added: 20, removed: 10),
                                    GitFile(path: "Sources/StatusBarView.swift", area: .unstaged, code: "M", added: 10, removed: 0),
                                    GitFile(path: "Tests/SessionStoreTests.swift", area: .unstaged, code: "A", added: 18, removed: 0)],
                            totalFiles: 5)
        return (snapshot, status, git)
    }
}
