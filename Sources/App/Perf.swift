import AppKit
import Darwin
import TerminalAdapter

/// Measurement run: `open -W --env TERMSPACE_PERF=<dir> Termspace.app` writes <dir>/perf.json and quits.
/// Numbers are for this process (the app), not the shells it starts; shells are reported separately.
@MainActor
enum Perf {
    static var requestedDir: URL? {
        ProcessInfo.processInfo.environment["TERMSPACE_PERF"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// phys_footprint: what Activity Monitor shows as "Memory".
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    /// CPU use of this process over `seconds` of idling, in percent of one core.
    static func idleCPU(_ seconds: Double) async -> Double {
        let c0 = cpuSeconds(), t0 = Date()
        try? await Task.sleep(for: .seconds(seconds))
        return (cpuSeconds() - c0) / Date().timeIntervalSince(t0) * 100
    }

    static func run(app: AppDelegate, dir: URL) async {
        let ws = app.workspace!, window = app.window!
        let test = SelfTest(dir: dir)
        var out: [String: Any] = [
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "machine": machine(), "ramGB": ProcessInfo.processInfo.physicalMemory / 1_073_741_824,
            "shell": "/bin/zsh -f (no rc files)", "vsync": false, "windowOcclusionIgnored": true, "appAssumedActive": true,
            "pollIntervalSeconds": 0.02,
        ]
        let write = {
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: dir.appendingPathComponent("perf.json"))
            }
        }
        guard let first = ws.focusedTab else { out["error"] = "no first tab"; write(); return }
        let firstOK = await test.wait(10, poll: .milliseconds(20)) { Self.inked(first.surface) }
        let firstAt = Date() // before the cost loop below, or it would be counted as start-up
        out["firstFrameOK"] = firstOK
        if !firstOK { out["error"] = "first frame never rendered" }
        // The poll's own cost adds to its 20 ms step; record it so the resolution is honest.
        let s0 = Date()
        for _ in 0..<10 { _ = Self.inked(first.surface) }
        out["snapshotCostMs"] = round1(Date().timeIntervalSince(s0) * 100)
        // Process start (from the kernel) to the first frame with text: covers dyld, app and shell start.
        if let started = processStart() { out["startToFirstFrameSeconds"] = round2(firstAt.timeIntervalSince(started)) }

        var rows: [[String: Any]] = []
        var vertical = true
        for target in [1, 4, 8, 12] where out["error"] == nil {
            while ws.groups.count < target {
                // Split the largest group so panes stay usable, alternating direction.
                if let biggest = ws.groups.max(by: { area(ws.view(for: $0)) < area(ws.view(for: $1)) }), let t = biggest.selected { ws.focus(t) }
                guard ws.split(vertical: vertical) != nil else { out["error"] = "split failed at \(ws.groups.count) panes"; break }
                vertical.toggle()
            }
            if out["error"] != nil { break }
            let allInked = await test.wait(10) { ws.groups.allSatisfy { g in g.selected.map { Self.inked($0.surface) } ?? false } }
            if !allInked { out["error"] = "not all \(target) panes rendered" }
            try? await Task.sleep(for: .seconds(2))
            let cpu = await idleCPU(5)
            rows.append(["panes": target, "allPanesRendered": allInked, "footprintMB": round1(footprintMB()), "idleCPUPercent": round1(cpu),
                         "shellsRSSMB": round1(childrenRSSMB())])
        }
        out["panes"] = rows

        // Heavy output in one pane: wall time for `seq` to print 2,000,000 lines through the terminal.
        // Only as the 12-pane result it is documented as; skipped after any error.
        if out["error"] == nil, let t = ws.groups.first?.selected {
            ws.focus(t)
            let c0 = cpuSeconds(), t0 = Date()
            let done = await test.runInShell("seq 1 2000000; echo done > '\(dir.path)/seq.txt'", expecting: "seq.txt", in: window)
            _ = await test.wait(60) { FileManager.default.fileExists(atPath: dir.appendingPathComponent("seq.txt").path) }
            let seqOK = done != nil || FileManager.default.fileExists(atPath: dir.appendingPathComponent("seq.txt").path)
            if !seqOK { out["error"] = "seq did not finish" }
            out["seq2M"] = ["ok": seqOK,
                            "wallSeconds": round1(Date().timeIntervalSince(t0)), "appCPUSeconds": round1(cpuSeconds() - c0)]
        }
        write()
    }

    private static func processStart() -> Date? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let t = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1e6)
    }
    private static func round2(_ x: Double) -> Double { (x * 100).rounded() / 100 }

    private static func inked(_ s: TerminalSurfaceView) -> Bool { SelfTest.inkRatio(s.snapshot()) > 0.0003 }
    private static func area(_ v: NSView?) -> CGFloat { (v?.bounds.width ?? 0) * (v?.bounds.height ?? 0) }
    private static func round1(_ x: Double) -> Double { (x * 10).rounded() / 10 }

    private static func machine() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    /// Resident memory of all descendant processes (login → bash/zsh), via `ps`.
    private static func childrenRSSMB() -> Double {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid=,rss="]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var parent: [Int32: Int32] = [:], rss: [Int32: Double] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: " ").compactMap { Double($0) }
            guard f.count == 3 else { continue }
            parent[Int32(f[0])] = Int32(f[1]); rss[Int32(f[0])] = f[2]
        }
        let me = getpid()
        func isDescendant(_ pid: Int32) -> Bool {
            var p = parent[pid]
            while let q = p, q > 1 { if q == me { return true }; p = parent[q] }
            return false
        }
        // Skip ps itself: it is our child too.
        return rss.filter { $0.key != p.processIdentifier && isDescendant($0.key) }.values.reduce(0, +) / 1024
    }
}
