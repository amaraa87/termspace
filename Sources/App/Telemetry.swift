import Foundation
import Network
import Security

// Claude Code's own OpenTelemetry token and cost counters, received on this Mac while
// Settings → AI Tools → Claude Code → Local usage telemetry is on (off by default). New terminals are told to
// export metrics only (no logs: no prompts, replies or tool details) as OTLP/HTTP JSON to a listener
// on 127.0.0.1 with a per-launch bearer token. The inspector shows the figures beside the
// transcript's, never in their place: telemetry starts with the process, and hides the names of
// third-party skills, plugins, agents and MCP servers. Pure parts first, each checked by `selfCheck`.

/// One counter point, with only the attributes the inspector uses: email, account and org ids
/// are dropped while parsing.
struct TelemetryPoint: Equatable, Sendable {
    enum Metric: String, Sendable { case tokens = "claude_code.token.usage", cost = "claude_code.cost.usage" }
    var metric: Metric
    /// Temporality 2: a running total rather than what was added since the last export.
    var cumulative: Bool
    var session: String
    /// Only `OTLPMetrics.kept`.
    var attributes: [String: String]
    /// The metric, its temporality and every attribute as sent (effort, speed, … included), so two
    /// requests in one interval that differ only in effort are two series, not a retry.
    var series: Int
    /// Nanoseconds since 1970.
    var start: UInt64, end: UInt64
    var value: Double
}

enum OTLPMetrics {
    static let scope = "com.anthropic.claude_code"
    static let kept: Set<String> = ["type", "model", "query_source", "agent.name", "skill.name", "plugin.name", "mcp_server.name", "mcp_tool.name"]

    /// The points of an OTLP/HTTP JSON export request, nil when it is not one. Only Claude Code's
    /// scope and its two counters; temporality 1 (delta) or 2 (cumulative), anything else dropped;
    /// a value as a number or a string (protojson writes int64 as one), finite, 0…1e12. A point
    /// without a session id is counted in `unattributed` and not kept.
    static func points(_ body: Data) -> (points: [TelemetryPoint], unattributed: Int)? {
        guard let doc = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let resources = doc["resourceMetrics"] as? [[String: Any]] else { return nil }
        var out: [TelemetryPoint] = [], unattributed = 0
        for resource in resources {
            for scoped in resource["scopeMetrics"] as? [[String: Any]] ?? [] {
                // Other OpenTelemetry programs started in a tab report here too: theirs are dropped.
                guard (scoped["scope"] as? [String: Any])?["name"] as? String == scope else { continue }
                for metric in scoped["metrics"] as? [[String: Any]] ?? [] {
                    guard let name = (metric["name"] as? String).flatMap(TelemetryPoint.Metric.init), let sum = metric["sum"] as? [String: Any],
                          let temporality = number(sum["aggregationTemporality"]), temporality == 1 || temporality == 2 else { continue }
                    for point in sum["dataPoints"] as? [[String: Any]] ?? [] {
                        guard let value = number(point["asDouble"] ?? point["asInt"]), value.isFinite, value >= 0, value <= 1e12,
                              let start = nanos(point["startTimeUnixNano"]), let end = nanos(point["timeUnixNano"]) else { continue }
                        var all: [String: String] = [:]
                        for attribute in point["attributes"] as? [[String: Any]] ?? [] {
                            if let key = attribute["key"] as? String { all[key] = text(attribute["value"]) }
                        }
                        guard let session = all["session.id"], !session.isEmpty else { unattributed += 1; continue }
                        var h = Hasher()
                        h.combine(name.rawValue)
                        h.combine(temporality)
                        for key in all.keys.sorted() { h.combine(key); h.combine(all[key]) }
                        out.append(TelemetryPoint(metric: name, cumulative: temporality == 2, session: session, attributes: all.filter { kept.contains($0.key) },
                                                  series: h.finalize(), start: start, end: end, value: value))
                    }
                }
            }
        }
        return (out, unattributed)
    }

    /// A JSON number (never a Bool) or a number written as a string.
    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        return (v as? String).flatMap(Double.init)
    }

    private static func nanos(_ v: Any?) -> UInt64? {
        if let s = v as? String { return UInt64(s) }
        // Exactly, or not at all: `uint64Value` turns 1e100 into UInt64.max, a date in 2554.
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return UInt64(exactly: n) }
        return nil
    }

    /// An attribute's value ({"stringValue": …}, {"intValue": …}, …) as text.
    private static func text(_ v: Any?) -> String {
        guard let v = v as? [String: Any], let inner = v["stringValue"] ?? v["intValue"] ?? v["boolValue"] ?? v["doubleValue"] else { return "" }
        return inner as? String ?? "\(inner)"
    }
}

/// One session's usage as Claude Code's counters reported it, since that process started with
/// telemetry on. Delta points add, each once: an exporter's retry repeats a point's series, start
/// and end. A cumulative point is never added (each export would count everything again): it only
/// marks the figures partial. Bounded: 512 series, the 4096 newest points remembered for retries.
struct TelemetryUsage: Equatable, Sendable {
    /// By `query_source`: "main", "subagent", "auxiliary" (as sent; "" when a point names none).
    var bySource: [String: TokenUsage] = [:]
    var costBySource: [String: Double] = [:]
    /// Names as sent: "third-party" and "custom" are buckets Claude Code hid the names in.
    var byAgent: [String: Int] = [:], bySkill: [String: Int] = [:], byPlugin: [String: Int] = [:], byServer: [String: Int] = [:]
    /// The start of the earliest point and the end of the newest.
    var since: Date?, updated: Date?
    /// Something was left out: a cumulative point, or a series past the cap.
    var partial = false
    private var series: Set<Int> = []
    private var remembered: Set<Int> = []
    private var order: [Int] = []

    static let maxSeries = 512, maxRemembered = 4096, maxSessions = 32
    static let redacted: Set<String> = ["third-party", "custom", "custom_skill"]

    var total: TokenUsage { bySource.values.reduce(TokenUsage(), +) }
    var cost: Double { costBySource.values.reduce(0, +) }

    mutating func add(_ points: [TelemetryPoint]) {
        for p in points {
            // Claude Code is told to send deltas; a running total would be counted again with every export.
            if p.cumulative { partial = true; continue }
            var h = Hasher()
            h.combine(p.series)
            h.combine(p.start)
            h.combine(p.end)
            let key = h.finalize()
            guard !remembered.contains(key) else { continue } // a retry
            if !series.contains(p.series) {
                guard series.count < Self.maxSeries else { partial = true; continue }
                series.insert(p.series)
            }
            remembered.insert(key)
            order.append(key)
            // ponytail: a retry older than the 4096 newest points would count again; exporters retry within seconds.
            if order.count > Self.maxRemembered { remembered.remove(order.removeFirst()) }
            let source = p.attributes["query_source"] ?? ""
            let n = Int(p.value.rounded())
            switch p.metric {
            case .cost:
                costBySource[source, default: 0] += p.value
            case .tokens:
                var u = TokenUsage()
                switch p.attributes["type"] {
                case "input": u.input = n
                case "output": u.output = n
                case "cacheRead": u.cacheRead = n
                case "cacheCreation": u.cacheWrite = n
                default: continue // a kind of token this app does not know is not guessed at
                }
                bySource[source, default: TokenUsage()] = bySource[source, default: TokenUsage()] + u
                for (attribute, path) in [("agent.name", \Self.byAgent), ("skill.name", \Self.bySkill), ("plugin.name", \Self.byPlugin), ("mcp_server.name", \Self.byServer)] {
                    if let name = p.attributes[attribute], !name.isEmpty { self[keyPath: path][name] = saturating(self[keyPath: path][name] ?? 0, n) }
                }
            }
            let start = Date(timeIntervalSince1970: Double(p.start) / 1e9), end = Date(timeIntervalSince1970: Double(p.end) / 1e9)
            since = min(since ?? start, start)
            updated = max(updated ?? end, end)
        }
    }

    /// Adds an export's points to their sessions. At most `maxSessions`: a new one makes room by
    /// dropping the one updated longest ago.
    static func add(_ points: [TelemetryPoint], to sessions: inout [String: TelemetryUsage]) {
        for (session, own) in Dictionary(grouping: points, by: \.session) {
            if sessions[session] == nil, sessions.count >= maxSessions,
               let oldest = sessions.min(by: { ($0.value.updated ?? .distantPast, $0.key) < ($1.value.updated ?? .distantPast, $1.key) })?.key {
                sessions[oldest] = nil
            }
            sessions[session, default: TelemetryUsage()].add(own)
        }
    }

    /// An export request in the shape Claude Code 2.1.322 sent on 2026-11-12 (times as strings,
    /// values as `asDouble`, its identity attributes beside the counters'), one point per entry.
    static func export(_ points: [(metric: String, attributes: [String: String], value: Any)], start: UInt64 = 1_794_463_635_292_000_000,
                       end: UInt64 = 1_794_463_635_404_000_000, scope: String = OTLPMetrics.scope, temporality: Int = 1, valueKey: String = "asDouble") -> Data {
        let metrics: [[String: Any]] = points.map { p in
            ["name": p.metric, "unit": p.metric == TelemetryPoint.Metric.cost.rawValue ? "USD" : "tokens",
             "sum": ["aggregationTemporality": temporality, "isMonotonic": true,
                     "dataPoints": [["attributes": p.attributes.sorted { $0.key < $1.key }.map { ["key": $0.key, "value": ["stringValue": $0.value]] },
                                     "startTimeUnixNano": "\(start)", "timeUnixNano": "\(end)", valueKey: p.value]]]]
        }
        let doc: [String: Any] = ["resourceMetrics": [["resource": ["attributes": [["key": "service.name", "value": ["stringValue": "claude-code"]]]],
                                                       "scopeMetrics": [["scope": ["name": scope, "version": "2.1.322"], "metrics": metrics]]]]]
        return (try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys])) ?? Data()
    }

    /// The first captured run (`claude -p "say ok"` on Haiku): 38542 tokens, $0.00563306, for `session`.
    static func sampleExport(session: String) -> Data {
        let base = ["session.id": session, "user.email": "<email>", "organization.id": "<org>", "user.id": "<anon-id>", "terminal.type": "ghostty",
                    "model": "claude-haiku-5-5", "query_source": "main", "effort": "medium"]
        let tokens = TelemetryPoint.Metric.tokens.rawValue
        return export([(TelemetryPoint.Metric.cost.rawValue, base, 0.00563306)]
            + [("input", 2), ("output", 275), ("cacheRead", 11356), ("cacheCreation", 26909)].map { (tokens, base.merging(["type": $0.0]) { $1 }, $0.1) })
    }
}

/// What the inspector says about telemetry for the inspected session (the brief's labels, §11).
struct TelemetryState: Equatable, Sendable {
    /// .disabled (configured elsewhere), .available, .notReported, .disconnected.
    var availability: Availability
    /// Where Claude Code telemetry is already set up: "this app's environment", "~/.claude/settings.json", "managed settings".
    var place: String?
    /// `place` is a settings file that exists but could not be read (too large, not JSON, no
    /// access), so whether it sets telemetry is not known: left alone all the same.
    var unchecked = false

    /// nil while the switch is off (no telemetry block at all). `conflict` is `TelemetryEnvironment.conflict`'s.
    static func of(on: Bool, conflict: TelemetryState?, running: Bool, received: Bool) -> TelemetryState? {
        guard on else { return nil }
        if let conflict { return conflict }
        return TelemetryState(availability: !running ? .disconnected : received ? .available : .notReported)
    }
}

enum TelemetryEnvironment {
    /// What a new terminal gets while the receiver runs: metrics only, as JSON, every 5 s, as deltas,
    /// without account ids. The metrics' own endpoint, headers and protocol, not the generic ones,
    /// and no logs exporter: another OpenTelemetry program there keeps sending its traces and logs
    /// where it did (its metrics come here too). Not set on purpose: OTEL_LOG_TOOL_DETAILS, OTEL_LOG_USER_PROMPTS,
    /// OTEL_LOG_ASSISTANT_RESPONSES and OTEL_RESOURCE_ATTRIBUTES (the user's own stay theirs).
    static func variables(port: UInt16, token: String) -> [String: String] {
        ["CLAUDE_CODE_ENABLE_TELEMETRY": "1",
         "OTEL_METRICS_EXPORTER": "otlp",
         "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL": "http/json",
         "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT": "http://127.0.0.1:\(port)/v1/metrics",
         "OTEL_EXPORTER_OTLP_METRICS_HEADERS": "Authorization=Bearer \(token)",
         "OTEL_METRIC_EXPORT_INTERVAL": "5000",
         "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE": "delta",
         "OTEL_METRICS_INCLUDE_ACCOUNT_UUID": "false"]
    }

    static func setsTelemetry(_ key: String) -> Bool { key == "CLAUDE_CODE_ENABLE_TELEMETRY" || key.hasPrefix("OTEL_") }

    /// Where Claude Code telemetry is already set up (a `.disabled` state naming it), or nil. Then
    /// nothing is injected: settings override only the keys they set, so a mix could send our token
    /// to another collector, or its credentials to us. A settings file that could not be read
    /// (`doc` nil) counts too: what it sets is not known. Exports in a shell rc file run after ours (the
    /// metrics' own `OTEL_EXPORTER_OTLP_METRICS_*` there win; the general endpoint does not override ours)
    /// and cannot be seen here.
    static func conflict(inherited: [String: String], settings: [(place: String, doc: [String: Any]?)]) -> TelemetryState? {
        // Ghostty copies the app's own environment into every terminal.
        if inherited.keys.contains(where: setsTelemetry) { return TelemetryState(availability: .disabled, place: "this app's environment") }
        return settings.first { s in s.doc.map { $0["otelHeadersHelper"] != nil || ($0["env"] as? [String: Any])?.keys.contains(where: setsTelemetry) == true } ?? true }
            .map { TelemetryState(availability: .disabled, place: $0.place, unchecked: $0.doc == nil) }
    }

    /// The Claude Code folders whose `settings.json` can set it: ~/.claude and every ~/.claude-*,
    /// whether or not a session ever ran there (`ClaudeSessions.configFolders` wants a sessions
    /// folder), and the app's own CLAUDE_CONFIG_DIR, which its terminals inherit.
    static func settingsFolders(home: URL, inherited: [String: String]) -> [URL] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []).filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted()
        let folders = names.map { home.appendingPathComponent($0, isDirectory: true) }
        guard let own = inherited["CLAUDE_CONFIG_DIR"], own.hasPrefix("/") else { return folders }
        let url = URL(fileURLWithPath: own, isDirectory: true)
        return folders.contains { $0.standardizedFileURL.path == url.standardizedFileURL.path } ? folders : folders + [url]
    }

    /// The settings that can set it: `settings.json` in each of `folders`, and managed settings
    /// (`managed-settings.json` and `managed-settings.d/*.json`, per code.claude.com/docs/en/managed-settings).
    /// Read only, at most 64 KB each; a file that is there but not read as a JSON object (larger,
    /// not JSON, no access, not a plain file) comes back with `doc` nil, and a missing one not at all.
    static func settingsDocuments(folders: [URL], managed: URL?) -> [(place: String, doc: [String: Any]?)] {
        func doc(_ path: String, _ place: String) -> (place: String, doc: [String: Any]?)? {
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return (place, boundedFile(at: path, limit: 64 << 10).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] })
        }
        var out = folders.compactMap { folder in
            let path = folder.appendingPathComponent("settings.json").path
            return doc(path, (path as NSString).abbreviatingWithTildeInPath)
        }
        if let managed {
            let dropIns = ((try? FileManager.default.contentsOfDirectory(atPath: managed.appendingPathComponent("managed-settings.d").path)) ?? [])
                .filter { $0.hasSuffix(".json") }.sorted().map { managed.appendingPathComponent("managed-settings.d").appendingPathComponent($0).path }
            out += ([managed.appendingPathComponent("managed-settings.json").path] + dropIns).compactMap { doc($0, "managed settings") }
        }
        return out
    }
}

/// The loopback OTLP/HTTP listener. Every mutable field below is touched only on `queue`, except
/// `port`, set once before `start` returns.
final class TelemetryReceiver: @unchecked Sendable {
    let token: String
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.amaraa87.termspace.telemetry", qos: .utility)
    private let onChange: @MainActor @Sendable (TelemetryReceiver, [String: TelemetryUsage]) -> Void
    private var sessions: [String: TelemetryUsage] = [:]
    private var open = 0
    private var publishing = false
    private var stopped = false

    static let headerLimit = 16 << 10, bodyLimit = 1 << 20, maxConnections = 8, timeout: TimeInterval = 5

    /// One request being read.
    private final class Exchange: @unchecked Sendable {
        let message = CFHTTPMessageCreateEmpty(nil, true).takeRetainedValue()
        var received = 0
        /// Set once the header passed `verdict`.
        var length: Int?
    }

    private init(listener: NWListener, token: String, onChange: @escaping @MainActor @Sendable (TelemetryReceiver, [String: TelemetryUsage]) -> Void) {
        (self.listener, self.token, self.onChange) = (listener, token, onChange)
    }

    /// Listening on 127.0.0.1 at a free port, or nil. Waits up to 1 s for the port, so it is known
    /// before any terminal starts. `onChange` gets a copy of every session's usage, at most twice a second.
    static func start(onChange: @escaping @MainActor @Sendable (TelemetryReceiver, [String: TelemetryUsage]) -> Void) -> TelemetryReceiver? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let parameters = NWParameters.tcp
        // Loopback only: nothing on the network can connect, and no firewall exception is needed.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        guard let listener = try? NWListener(using: parameters) else { return nil }
        let receiver = TelemetryReceiver(listener: listener, token: bytes.map { String(format: "%02x", $0) }.joined(), onChange: onChange)
        let settled = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak receiver] connection in
            guard let receiver else { connection.cancel(); return }
            receiver.accept(connection)
        }
        listener.start(queue: receiver.queue)
        guard settled.wait(timeout: .now() + 1) == .success, case .ready = listener.state, let port = listener.port?.rawValue, port != 0 else {
            listener.cancel()
            return nil
        }
        receiver.port = port
        return receiver
    }

    /// Forgets what was received and refuses every new connection. Nothing is published after this.
    /// The port stays bound while this object lives: terminals that were given it still send there,
    /// and a program that took it once freed would get their exports.
    func stop() {
        queue.async { self.stopped = true; self.sessions = [:] }
    }

    /// The status for a request's header: 200 = read its body. Host must be this listener's
    /// (against DNS rebinding); the bearer is compared in constant time; JSON only, which with the
    /// header also stops a web page's cross-site POST (both need a CORS preflight nobody answers).
    static func verdict(method: String, path: String, headers: [String: String], token: String, port: UInt16) -> Int {
        guard method == "POST" else { return 405 }
        guard path == "/v1/metrics" else { return 404 } // only metrics are sent here
        let host = headers["host"]?.lowercased()
        guard host == "127.0.0.1:\(port)" || host == "localhost:\(port)" else { return 421 }
        guard same(headers["authorization"] ?? "", "Bearer " + token) else { return 401 }
        guard headers["content-type"]?.lowercased().hasPrefix("application/json") == true, headers["content-encoding"] == nil else { return 415 }
        guard let length = headers["content-length"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), length >= 0 else { return 411 }
        return length > bodyLimit ? 413 : 200
    }

    /// The header past `headerLimit`: still incomplete after that many bytes, or complete but
    /// longer (a whole large header can come in one read, beside the start of its body).
    static func headerTooLarge(received: Int, body: Int, complete: Bool) -> Bool {
        (complete ? received - body : received) > headerLimit
    }

    /// Equal, in a time that does not depend on where they differ.
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, open < Self.maxConnections else { connection.cancel(); return }
        open += 1
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed: connection.cancel()
            case .cancelled: self?.open -= 1
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.timeout) { connection.cancel() }
        receive(connection, Exchange())
    }

    private func receive(_ connection: NWConnection, _ exchange: Exchange) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, done, error in
            guard let self, error == nil else { connection.cancel(); return }
            if let data, !data.isEmpty {
                exchange.received += data.count
                data.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: UInt8.self).baseAddress { _ = CFHTTPMessageAppendBytes(exchange.message, base, data.count) }
                }
            }
            if let status = self.answer(exchange) { self.reply(connection, status); return }
            if done { connection.cancel(); return }
            self.receive(connection, exchange)
        }
    }

    /// The status to answer with, or nil to read on. A body is read until its Content-Length has
    /// arrived (a post can come in pieces).
    private func answer(_ x: Exchange) -> Int? {
        if x.length == nil {
            let complete = CFHTTPMessageIsHeaderComplete(x.message)
            let bodySoFar = complete ? ((CFHTTPMessageCopyBody(x.message)?.takeRetainedValue()).map(CFDataGetLength) ?? 0) : 0
            if Self.headerTooLarge(received: x.received, body: bodySoFar, complete: complete) { return 431 }
            guard complete else { return nil }
            let method = CFHTTPMessageCopyRequestMethod(x.message)?.takeRetainedValue() as String? ?? ""
            let path = (CFHTTPMessageCopyRequestURL(x.message)?.takeRetainedValue() as URL?)?.path ?? ""
            let fields = CFHTTPMessageCopyAllHeaderFields(x.message)?.takeRetainedValue() as? [String: String] ?? [:]
            // Received headers are never logged: a stray credential must not end up in a log.
            let headers = Dictionary(fields.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
            let status = Self.verdict(method: method, path: path, headers: headers, token: token, port: port)
            guard status == 200 else { return status }
            x.length = headers["content-length"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        let length = x.length ?? 0
        let body = CFHTTPMessageCopyBody(x.message)?.takeRetainedValue() as Data? ?? Data()
        guard body.count >= length else { return nil }
        guard let parsed = OTLPMetrics.points(body.prefix(length)) else { return 400 }
        add(parsed.points)
        return 200
    }

    private func reply(_ connection: NWConnection, _ status: Int) {
        let text = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func add(_ points: [TelemetryPoint]) {
        guard !stopped, !points.isEmpty else { return }
        TelemetryUsage.add(points, to: &sessions)
        guard !publishing else { return }
        publishing = true
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.stopped else { return }
            self.publishing = false
            let copy = self.sessions
            Task { @MainActor in self.onChange(self, copy) }
        }
    }
}

extension TelemetryUsage {
    /// The parser, the delta-only usage, the request rules and the variables. Empty = all good.
    /// `tmp` = a folder it may write settings fixtures into.
    static func selfCheck(in tmp: URL) -> [String] {
        var failed: [String] = []
        func expect(_ got: String?, _ want: String?, _ what: String) { if got != want { failed.append("\(what): \"\(got ?? "nil")\", want \"\(want ?? "nil")\"") } }
        let tokens = TelemetryPoint.Metric.tokens.rawValue, costs = TelemetryPoint.Metric.cost.rawValue
        func parsed(_ d: Data) -> [TelemetryPoint] { OTLPMetrics.points(d)?.points ?? [] }
        func usage(_ d: [Data]) -> TelemetryUsage { var u = TelemetryUsage(); d.forEach { u.add(parsed($0)) }; return u }
        func t(_ u: TokenUsage?) -> String { u.map { "\($0.input)/\($0.output)/\($0.cacheRead)/\($0.cacheWrite)" } ?? "nil" }
        func four(_ attributes: [String: String], _ values: [Int]) -> [(metric: String, attributes: [String: String], value: Any)] {
            zip(["input", "output", "cacheRead", "cacheCreation"], values).map { (tokens, attributes.merging(["type": $0.0]) { $1 }, $0.1) }
        }

        // 1. The captured run: its four counts, its cost, its start; identity attributes dropped.
        let run1 = sampleExport(session: "s1")
        let one = usage([run1])
        expect("\(parsed(run1).count) \(t(one.bySource["main"])) \(one.total.total) \(abs(one.cost - 0.00563306) < 1e-12) \(one.since.map { "\($0.timeIntervalSince1970)" } ?? "nil")",
               "5 2/275/11356/26909 38542 true 1794463635.292", "the captured run")
        expect(Set(parsed(run1).flatMap(\.attributes.keys)).sorted().joined(separator: ",") + " " + "\(parsed(run1).contains { $0.attributes.values.contains { ["<email>", "<org>", "<anon-id>"].contains($0) } })",
               "model,query_source,type false", "email, account and org ids are dropped")
        // 2. The same export again (an exporter's retry): counted once. Two requests that differ only in effort: both.
        expect("\(usage([run1, run1]).total.total)", "38542", "a retried export is counted once")
        let main = ["session.id": "s1", "query_source": "main", "type": "output"]
        let efforts = export([(tokens, main.merging(["effort": "medium"]) { $1 }, 275), (tokens, main.merging(["effort": "high"]) { $1 }, 100)])
        expect("\(usage([efforts]).bySource["main"]?.output ?? -1)", "375", "two series in one interval are not a retry")
        // 3. A subagent, by its type; its cost in its own category.
        let sub = ["session.id": "s1", "query_source": "subagent", "agent.name": "general-purpose"]
        let two = usage([run1, export(four(sub, [2, 4, 0, 26099]) + [(costs, sub, 0.003264575)], start: 1_794_463_686_067_000_000, end: 1_794_463_686_119_000_000)])
        expect("\(two.bySource["subagent"]?.total ?? -1) \(two.byAgent["general-purpose"] ?? -1) \(two.costBySource["subagent"] ?? -1) \(two.total.total)",
               "26105 26105 0.003264575 64647", "a subagent's tokens, by agent type, and its cost")
        // 4. A third-party plugin's skill: the hidden names as sent.
        let skill = ["session.id": "s1", "query_source": "main", "skill.name": "third-party", "plugin.name": "third-party", "mcp_server.name": "custom"]
        let three = usage([export(four(skill, [2, 1050, 14083, 25312]))])
        expect("\(three.bySkill["third-party"] ?? -1) \(three.byPlugin["third-party"] ?? -1) \(three.byServer["custom"] ?? -1)", "40447 40447 40447", "redacted buckets as sent")
        // 5. A cumulative point is not added, and marks the figures partial.
        var cumulative = usage([run1])
        cumulative.add(parsed(export(four(main, [1000, 1000, 1000, 1000]), start: 1, end: 2, temporality: 2)))
        expect("\(cumulative.total.total) \(cumulative.partial) \(one.partial)", "38542 true false", "a cumulative point is dropped and marks partial")
        // 6. Values: an int64 as a string or a number; NaN, negative or huge dropped.
        let input = ["session.id": "s1", "query_source": "main", "type": "input"]
        expect("\(usage([export([(tokens, input, "42")], valueKey: "asInt")]).total.total) \(usage([export([(tokens, input, 7)], valueKey: "asInt")]).total.total)", "42 7", "asInt as a string or a number")
        expect([export([(tokens, input, "NaN")]), export([(tokens, input, -5)]), export([(tokens, input, 1e20)]), export([(tokens, input, true)])].map { "\(parsed($0).count)" }.joined(separator: " "),
               "0 0 0 0", "NaN, negative, huge and Bool values are dropped")
        // 7. Another program's scope or metric: nothing kept. An unknown token type: not guessed at.
        expect("\(parsed(export([(tokens, input, 5)], scope: "my-app")).count) \(parsed(export([("http.server.duration", input, 5)])).count)", "0 0", "foreign scope and metric")
        expect("\(usage([export([(tokens, input.merging(["type": "reasoning"]) { $1 }, 5)])]).total.total)", "0", "an unknown token type is not counted")
        expect("\(parsed(export([(tokens, input, 5)], temporality: 0)).count) \(OTLPMetrics.points(Data("nope".utf8)) == nil) \(OTLPMetrics.points(Data("[1]".utf8)) == nil)",
               "0 true true", "unknown temporality, and a body that is no export")
        // Times as JSON numbers: kept only when exactly a UInt64 (1e100 is not a date in 2554).
        func at(_ end: String) -> [TelemetryPoint] {
            parsed(Data(String(decoding: export([(tokens, input, 5)], start: 1, end: 2), as: UTF8.self).replacingOccurrences(of: #""timeUnixNano":"2""#, with: #""timeUnixNano":\#(end)"#).utf8))
        }
        expect(["1e100", "1.5", "-1", #""18446744073709551616""#, "1794463635404000123"].map { at($0).first.map { "\($0.end)" } ?? "-" }.joined(separator: " "),
               "- - - - 1794463635404000123", "numeric and string times: exact, or the point is dropped")
        // 8. No session id: counted as unattributed, nothing stored.
        expect(OTLPMetrics.points(export([(tokens, ["type": "input"], 5)])).map { "\($0.points.count) \($0.unattributed)" }, "0 1", "a point without a session")
        // 9. At most 512 series.
        var many = TelemetryUsage()
        many.add(parsed(export((0..<600).map { (tokens, input.merging(["model": "m\($0)"]) { $1 }, 1) })))
        expect("\(many.total.total) \(many.partial)", "512 true", "the series cap")
        // A sequence: a point remembered (a retry is dropped) until 4096 newer ones pushed it out.
        var memory = usage([run1])
        let burst = (0..<4096).map { i in export([(tokens, input, 1)], start: 10 + UInt64(i), end: 11 + UInt64(i)) }.flatMap(parsed)
        memory.add(Array(burst.prefix(10)))
        memory.add(parsed(run1))
        let before = memory.total.total
        memory.add(Array(burst.dropFirst(10)))
        memory.add(parsed(run1))
        expect("\(before) \(memory.total.total)", "38552 81180", "a retry is dropped while remembered; one older than the 4096 newest points counts again")
        // Sessions: at most 32, the one updated longest ago makes room; one already kept is updated in place.
        var sessions: [String: TelemetryUsage] = [:]
        for i in 0..<32 { add(parsed(export([(tokens, input.merging(["session.id": "s\(i)"]) { $1 }, 1)], start: UInt64(i) * 10, end: UInt64(i) * 10 + 5)), to: &sessions) }
        add(parsed(export([(tokens, input.merging(["session.id": "s0"]) { $1 }, 1)], start: 900, end: 905)), to: &sessions)
        add(parsed(export([(tokens, input.merging(["session.id": "new"]) { $1 }, 1)], start: 1000, end: 1005)), to: &sessions)
        expect("\(sessions.count) \(sessions["s1"] == nil) \(sessions["s0"]?.total.total ?? -1) \(sessions["new"] != nil)", "32 true 2 true", "the session cap drops the one updated longest ago")
        // 10. The request rules.
        let ok = ["host": "127.0.0.1:4318", "authorization": "Bearer t0k", "content-type": "application/json", "content-length": "7243"]
        func v(_ change: [String: String?], method: String = "POST", path: String = "/v1/metrics") -> String {
            var h = ok
            for (k, value) in change { h[k] = value }
            return "\(TelemetryReceiver.verdict(method: method, path: path, headers: h, token: "t0k", port: 4318))"
        }
        expect([v([:]), v(["authorization": "Bearer t0x"]), v(["authorization": nil]), v(["authorization": "Bearer t0k "]), v(["content-type": "text/plain"]),
                v(["content-encoding": "gzip"]), v(["content-length": "\(2 << 20)"]), v(["content-length": "\(1 << 20)"]), v(["content-length": nil]), v(["content-length": "-1"]), v([:], method: "GET"),
                v([:], path: "/v1/logs"), v(["host": "evil.example:4318"]), v(["host": "localhost:4318"]), v(["host": "127.0.0.1:4319"]), v(["content-type": "application/json; charset=utf-8"])].joined(separator: " "),
               "200 401 401 401 415 415 413 200 411 411 405 404 421 200 421 200", "the request rules")
        let limit = TelemetryReceiver.headerLimit
        expect([TelemetryReceiver.headerTooLarge(received: 24 << 10, body: 0, complete: true), TelemetryReceiver.headerTooLarge(received: (10 + 60) << 10, body: 60 << 10, complete: true),
                TelemetryReceiver.headerTooLarge(received: limit + 1, body: 0, complete: false), TelemetryReceiver.headerTooLarge(received: limit, body: 0, complete: false)].map { "\($0)" }.joined(separator: " "),
               "true false true false", "the header cap, also for a whole header in one read")
        // 11. The variables, and where telemetry already set up elsewhere stops them.
        expect(TelemetryEnvironment.variables(port: 4318, token: "t").sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "),
               "CLAUDE_CODE_ENABLE_TELEMETRY=1 OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=http://127.0.0.1:4318/v1/metrics OTEL_EXPORTER_OTLP_METRICS_HEADERS=Authorization=Bearer t "
                + "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL=http/json OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta OTEL_METRICS_EXPORTER=otlp OTEL_METRICS_INCLUDE_ACCOUNT_UUID=false OTEL_METRIC_EXPORT_INTERVAL=5000",
               "the eight variables: the metrics' own endpoint, headers and protocol, no logs exporter")
        let user = "~/.claude/settings.json"
        func s(_ x: TelemetryState?) -> String { x.map { "\($0.availability)\($0.place.map { " " + $0 } ?? "")\($0.unchecked ? " unchecked" : "")" } ?? "nil" }
        expect([TelemetryEnvironment.conflict(inherited: [:], settings: []), TelemetryEnvironment.conflict(inherited: ["OTEL_EXPORTER_OTLP_ENDPOINT": "x"], settings: []),
                TelemetryEnvironment.conflict(inherited: ["CLAUDE_CODE_ENABLE_TELEMETRY": "0", "PATH": "/bin"], settings: []),
                TelemetryEnvironment.conflict(inherited: ["PATH": "/bin"], settings: [(user, ["env": ["OTEL_METRICS_EXPORTER": "otlp"]])]),
                TelemetryEnvironment.conflict(inherited: [:], settings: [(user, ["env": ["CLAUDE_CODE_PLUGIN_DIRS": "/p"]]), ("managed settings", ["otelHeadersHelper": "/x"])]),
                TelemetryEnvironment.conflict(inherited: [:], settings: [(user, ["env": ["CLAUDE_CODE_PLUGIN_DIRS": "/p"]])]),
                TelemetryEnvironment.conflict(inherited: [:], settings: [(user, ["env": ["CLAUDE_CODE_PLUGIN_DIRS": "/p"]]), ("managed settings", nil)])].map(s).joined(separator: " | "),
               "nil | disabled this app's environment | disabled this app's environment | disabled ~/.claude/settings.json | disabled managed settings | nil | disabled managed settings unchecked",
               "where telemetry is already set up, or a settings file could not be read")
        // The files: every ~/.claude* folder, a session run there or not, and the app's own CLAUDE_CONFIG_DIR;
        // a file that is there but too large is unchecked, a missing one is nothing.
        let fm = FileManager.default, home = tmp.appendingPathComponent("telemetry-home", isDirectory: true), managed = tmp.appendingPathComponent("telemetry-managed", isDirectory: true)
        try? fm.removeItem(at: home); try? fm.removeItem(at: managed)
        func write(_ text: String, _ url: URL) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        write(#"{"env": {"OTEL_EXPORTER_OTLP_ENDPOINT": "http://collector:4318"}}"#, home.appendingPathComponent(".claude/settings.json"))
        write(#"{"pad": ""# + String(repeating: "a", count: 70 << 10) + #""}"#, home.appendingPathComponent(".claude-big/settings.json"))
        write(#"{"env": {"CLAUDE_CODE_PLUGIN_DIRS": "/p"}}"#, home.appendingPathComponent(".claude-work/settings.json"))
        try? fm.createDirectory(at: home.appendingPathComponent(".claude-empty/sessions"), withIntermediateDirectories: true)
        write(#"{"otelHeadersHelper": "/x"}"#, home.appendingPathComponent("elsewhere/settings.json"))
        write(#"{"env": {}}"#, managed.appendingPathComponent("managed-settings.json"))
        write(#"{"env": {"OTEL_METRICS_EXPORTER": "otlp"}}"#, managed.appendingPathComponent("managed-settings.d/10-otel.json"))
        let folders = TelemetryEnvironment.settingsFolders(home: home, inherited: ["CLAUDE_CONFIG_DIR": home.appendingPathComponent("elsewhere").path])
        expect(folders.map(\.lastPathComponent).joined(separator: " ") + " | "
               + "\(TelemetryEnvironment.settingsFolders(home: home, inherited: ["CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude").path + "/"]).count)",
               ".claude .claude-big .claude-empty .claude-work elsewhere | 4", "the folders whose settings can set telemetry")
        let docs = TelemetryEnvironment.settingsDocuments(folders: folders, managed: managed)
        expect(docs.map { "\(($0.place as NSString).lastPathComponent == "settings.json" ? URL(fileURLWithPath: $0.place).deletingLastPathComponent().lastPathComponent : $0.place)=\($0.doc == nil ? "unread" : "read")" }.joined(separator: " "),
               ".claude=read .claude-big=unread .claude-work=read elsewhere=read managed settings=read managed settings=read", "the settings files, read or not")
        expect([s(TelemetryEnvironment.conflict(inherited: [:], settings: docs).map { TelemetryState(availability: $0.availability, place: $0.place.map { ($0 as NSString).lastPathComponent }, unchecked: $0.unchecked) }),
                s(TelemetryEnvironment.conflict(inherited: [:], settings: Array(docs.dropFirst())).map { TelemetryState(availability: $0.availability, place: URL(fileURLWithPath: $0.place ?? "").deletingLastPathComponent().lastPathComponent, unchecked: $0.unchecked) }),
                s(TelemetryEnvironment.conflict(inherited: [:], settings: Array(docs.dropFirst(2))).map { TelemetryState(availability: $0.availability, place: URL(fileURLWithPath: $0.place ?? "").deletingLastPathComponent().lastPathComponent) }),
                s(TelemetryEnvironment.conflict(inherited: [:], settings: Array(docs.dropFirst(4))))].joined(separator: " | "),
               "disabled settings.json | disabled .claude-big unchecked | disabled elsewhere | disabled managed settings", "telemetry set up in a folder no session ran in, an unreadable file, CLAUDE_CONFIG_DIR, a managed drop-in")
        try? fm.removeItem(at: home); try? fm.removeItem(at: managed)
        // What the inspector is told.
        let elsewhere = TelemetryState(availability: .disabled, place: "managed settings")
        expect([TelemetryState.of(on: false, conflict: elsewhere, running: true, received: true), .of(on: true, conflict: elsewhere, running: false, received: false),
                .of(on: true, conflict: elsewhere, running: true, received: true), .of(on: true, conflict: nil, running: false, received: false), .of(on: true, conflict: nil, running: true, received: false), .of(on: true, conflict: nil, running: true, received: true)].map(s).joined(separator: " | "),
               "nil | disabled managed settings | disabled managed settings | disconnected | notReported | available",
               "the telemetry state (set up elsewhere wins, also over a receiver still running for open terminals)")
        expect("\(TelemetryReceiver.same("abc", "abc")) \(TelemetryReceiver.same("abc", "abd")) \(TelemetryReceiver.same("abc", "abcd"))", "true false false", "the token compare")
        return failed
    }
}
