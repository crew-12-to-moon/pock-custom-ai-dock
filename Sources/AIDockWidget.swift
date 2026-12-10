//
//  AIDockWidget.swift
//  AI Dock — a Pock widget for Claude desktop + ChatGPT desktop.
//
//  Style: green-phosphor fighter-jet HUD (monospace, corner brackets, segmented gauges, scanlines).
//
//  Touch Bar layout:
//    [Claude] [5h 42% · wk 18% / today 1.2M] [Opus ▾] [+]  |  [ChatGPT] [Auto ▾] [+]
//
//  - Tap an app icon: launch / bring the app to the front (• = running).
//  - Tap "+": open the app and start a new chat (⌘N).
//  - Tap the model chip: pick a model; the widget opens the app's model menu
//    and clicks the matching item through the Accessibility API.
//  - Usage: Claude plan limits (5-hour and weekly %) from Anthropic's OAuth usage
//    endpoint, using the token Claude Code keeps in your Keychain, plus today's
//    Claude Code tokens summed from ~/.claude/projects/**/*.jsonl.
//
//  Built without Xcode/PockKit: PKWidget is an Objective-C protocol named "PKWidget",
//  so declaring it here with the same ObjC name is enough for Pock to recognise the class.
//

import AppKit
import ApplicationServices

// MARK: - PockKit protocol (same Objective-C name as PockKit's)

@objc(PKWidget) public protocol PKWidget: AnyObject {
    static var identifier: String { get }
    var customizationLabel: String { get set }
    var view: NSView! { get set }
    init()
    @objc optional var imageForCustomization: NSImage { get }
    @objc optional func prepareForCustomization()
    @objc optional func viewWillAppear()
    @objc optional func viewDidAppear()
    @objc optional func viewWillDisappear()
    @objc optional func viewDidDisappear()
}

// MARK: - Settings (change with `defaults write io.github.crew-12-to-moon.aidock <key> ...`)

private let kBundleID = "io.github.crew-12-to-moon.aidock"

private struct Settings {
    static let d: UserDefaults = UserDefaults(suiteName: ProcessInfo.processInfo.environment["AIDOCK_TEST_SUITE"] ?? kBundleID) ?? .standard

    static var claudeModels: [String] { d.stringArray(forKey: "ClaudeModels") ?? ["Opus", "Sonnet", "Haiku"] }
    static var chatGPTModels: [String] { d.stringArray(forKey: "ChatGPTModels") ?? ["Auto", "Instant", "Thinking", "Pro"] }
    /// Words that appear on each app's model-picker button, used to find it.
    static var claudeButtonHints: [String] { d.stringArray(forKey: "ClaudeModelButtonHints") ?? ["Opus", "Sonnet", "Haiku", "Fable", "model"] }
    static var chatGPTButtonHints: [String] { d.stringArray(forKey: "ChatGPTModelButtonHints") ?? ["ChatGPT", "GPT", "model"] }
    /// Set to NO to never read the Keychain / call the usage endpoint.
    static var usePlanUsage: Bool {
        if ProcessInfo.processInfo.environment["AIDOCK_DISABLE_PLAN_USAGE"] != nil { return false }
        return d.object(forKey: "UsePlanUsage") as? Bool ?? true
    }
    static var refreshSeconds: TimeInterval { max(60, d.double(forKey: "RefreshSeconds").nonZero ?? 300) }

    static func lastModel(_ app: AIApp) -> String? { d.string(forKey: "LastModel.\(app.rawValue)") }
    static func setLastModel(_ app: AIApp, _ v: String) { d.set(v, forKey: "LastModel.\(app.rawValue)") }
}

private extension Double { var nonZero: Double? { self == 0 ? nil : self } }

// MARK: - Apps

private enum AIApp: String, CaseIterable {
    case claude, chatgpt

    var bundleIDs: [String] {
        switch self {
        case .claude: return ["com.anthropic.claudefordesktop"]
        case .chatgpt: return ["com.openai.chat", "com.openai.codex"]
        }
    }
    var displayName: String { self == .claude ? "Claude" : "ChatGPT" }
    var models: [String] { self == .claude ? Settings.claudeModels : Settings.chatGPTModels }
    var buttonHints: [String] { self == .claude ? Settings.claudeButtonHints : Settings.chatGPTButtonHints }

    /// Fallback when the bundle id differs from what we expect (e.g. the app was renamed).
    var fallbackPath: String { "/Applications/\(displayName).app" }

    var appURL: URL? {
        for id in bundleIDs {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return u }
        }
        return FileManager.default.fileExists(atPath: fallbackPath) ? URL(fileURLWithPath: fallbackPath) : nil
    }
    var running: NSRunningApplication? {
        for id in bundleIDs {
            if let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { return r }
        }
        if let path = appURL?.path {
            return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.path == path }
        }
        return nil
    }
    var icon: NSImage {
        let img: NSImage
        if let u = appURL { img = NSWorkspace.shared.icon(forFile: u.path) }
        else { img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil) ?? NSImage() }
        img.size = NSSize(width: 20, height: 20)
        return img
    }

    /// Launches or activates the app, then calls back with the running app.
    func bringToFront(_ done: ((NSRunningApplication?) -> Void)? = nil) {
        if let r = running {
            if #available(macOS 14.0, *) { r.activate() } else { r.activate(options: [.activateIgnoringOtherApps]) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { done?(r) }
            return
        }
        guard let url = appURL else { done?(nil); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, _ in
            // Give a freshly launched app time to draw its window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { done?(app) }
        }
    }
}

// MARK: - Usage

/// ChatGPT/Codex plan limits, as recorded by the Codex app in ~/.codex/sessions.
private struct GPTUsage {
    struct Window { var label: String; var pct: Double; var resets: Date? }
    var windows: [Window]
    var plan: String?
    var asOf: Date
}

private struct UsageSnapshot {
    var fiveHour: Double?     // percent 0–100
    var weekly: Double?       // percent 0–100
    var fiveHourReset: Date?
    var planError: String?
    /// True when the plan numbers are the last good ones, kept because a refresh failed.
    var stale = false
    /// When the (stale) plan numbers were actually measured.
    var asOf: Date?
    var gpt: GPTUsage?
    var todayTokens: Int = 0
    var todayModel: String?
}

private enum UsageFetcher {

    static func fetch() -> UsageSnapshot {
        var s = UsageSnapshot()
        let file = readStatusFile()
        let fileAge = file.map { Date().timeIntervalSince($0.at) } ?? .infinity
        if let f = file, fileAge < 10 * 60 {
            // Fresh numbers from Claude Code: no login, Keychain or network needed.
            s.fiveHour = f.five; s.weekly = f.week; s.fiveHourReset = f.reset; s.asOf = f.at
        } else if Settings.usePlanUsage { fetchPlan(into: &s) }
        else {
            // No Keychain / network: rely on Claude desktop's own record.
            desktopFallback(into: &s)
            if s.fiveHour == nil && s.weekly == nil { s.planError = "no data: open Claude" }
        }
        // No live numbers: use the saved Claude Code ones (up to 12h old, shown as stale with their age).
        if let f = file, fileAge < 12 * 3600, fileAge >= 10 * 60,
           (s.fiveHour == nil && s.weekly == nil) || (s.stale && f.at > (s.asOf ?? .distantPast)) {
            s.fiveHour = f.five; s.weekly = f.week; s.fiveHourReset = f.reset
            s.asOf = f.at; s.stale = true; s.planError = nil
        }
        // Preview only: AIDOCK_DEMO_USAGE="42,93" fakes the plan gauges.
        if let demo = ProcessInfo.processInfo.environment["AIDOCK_DEMO_USAGE"] {
            let v = demo.split(separator: ",").compactMap { Double($0) }
            s.fiveHour = v.first; s.weekly = v.count > 1 ? v[1] : nil
            s.fiveHourReset = Date().addingTimeInterval(8100)
        }
        scanClaudeCodeLogs(into: &s)
        scanCodex(into: &s)
        return s
    }

    // Plan numbers are cached so a failed refresh doesn't blank the gauges, and requests are
    // spaced out (and backed off on 429) because this endpoint is rate limited.
    private static let minInterval: TimeInterval = 90
    private static var d: UserDefaults { Settings.d }

    private static func log(_ line: String) {
        let url = ProcessInfo.processInfo.environment["AIDOCK_TEST_LOG"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/AIDock.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        guard let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }

    private static func loadCache(into s: inout UsageSnapshot) {
        guard let c = d.dictionary(forKey: "PlanCache"), let at = c["at"] as? Date,
              Date().timeIntervalSince(at) < 3600 else { return }
        s.asOf = at
        s.fiveHour = c["five"] as? Double
        s.weekly = c["week"] as? Double
        s.fiveHourReset = c["reset"] as? Date
        s.stale = true
    }

    /// Plan limits saved by the Claude Code status line (~/.claude/aidock-statusline.py).
    /// Same numbers as Claude's Usage screen; updated whenever Claude Code replies.
    static func readStatusFile() -> (five: Double?, week: Double?, reset: Date?, at: Date)? {
        let url = ProcessInfo.processInfo.environment["AIDOCK_TEST_STATUSFILE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/AIDock/claude-rate-limits.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ms = (obj["t"] as? NSNumber)?.doubleValue,
              let rl = obj["rate_limits"] as? [String: Any] else { return nil }

        func date(_ v: Any?) -> Date? {
            if let n = v as? NSNumber { let x = n.doubleValue; return Date(timeIntervalSince1970: x > 1e12 ? x / 1000 : x) }
            if let str = v as? String {
                let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return f.date(from: str) ?? ISO8601DateFormatter().date(from: str)
            }
            return nil
        }
        /// A window whose reset time has passed has rolled over: usage is back to 0.
        func window(_ keys: [String]) -> (Double?, Date?) {
            guard let w = keys.compactMap({ rl[$0] as? [String: Any] }).first else { return (nil, nil) }
            guard let pct = ["used_percentage", "utilization", "used_percent"].compactMap({ (w[$0] as? NSNumber)?.doubleValue }).first
            else { return (nil, nil) }
            let reset = date(w["resets_at"])
            if let r = reset, r < Date() { return (0, nil) }
            return (pct, reset)
        }
        let (five, fiveReset) = window(["five_hour", "fiveHour", "5h"])
        let (week, _) = window(["seven_day", "sevenDay", "weekly", "7d"])
        guard five != nil || week != nil else { return nil }
        return (five, week, fiveReset, Date(timeIntervalSince1970: ms / 1000))
    }

    /// Reads the newest plan-limit record the Codex app (ChatGPT desktop) wrote to its session logs.
    static func scanCodex(into s: inout UsageSnapshot) {
        let root = ProcessInfo.processInfo.environment["AIDOCK_TEST_CODEX"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return }
        var files: [(URL, Date)] = []
        for case let u as URL in en where u.pathExtension == "jsonl" {
            if let m = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate { files.append((u, m)) }
        }
        files.sort { $0.1 > $1.1 }

        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func find(_ x: Any) -> [String: Any]? {
            if let d = x as? [String: Any] {
                if let r = d["rate_limits"] as? [String: Any] { return r }
                for v in d.values { if let r = find(v) { return r } }
            } else if let a = x as? [Any] { for v in a { if let r = find(v) { return r } } }
            return nil
        }
        func label(_ minutes: Double) -> String {
            let m = Int(minutes)
            switch m {
            case 300: return "5H"
            case 10080: return "WK"
            case 43200: return "30D"
            default:
                if m % 1440 == 0 { return "\(m / 1440)D" }
                if m % 60 == 0 { return "\(m / 60)H" }
                return "\(m)M"
            }
        }

        var best: (Date, [String: Any])?
        for (url, _) in files.prefix(6) {
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? h.close() }
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: size > 600_000 ? size - 600_000 : 0)
            guard let text = String(data: h.readDataToEndOfFile(), encoding: .utf8) else { continue }
            for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
                guard let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let rl = find(o), rl["primary"] is [String: Any],
                      let ts = o["timestamp"] as? String, let when = iso.date(from: ts) else { continue }
                if best == nil || when > best!.0 { best = (when, rl) }
                break
            }
        }
        guard let (when, rl) = best else { return }
        var windows: [GPTUsage.Window] = []
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any], let used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let resets = (w["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            let expired = resets.map { $0 < Date() } ?? false      // that window has rolled over since
            windows.append(.init(label: label((w["window_minutes"] as? NSNumber)?.doubleValue ?? 0),
                                 pct: expired ? 0 : used, resets: expired ? nil : resets))
        }
        guard !windows.isEmpty else { return }
        s.gpt = GPTUsage(windows: windows, plan: rl["plan_type"] as? String, asOf: when)
    }

    /// Claude desktop records the account's plan usage itself (fh = 5-hour %, sd = weekly %).
    /// It's updated only now and then, so numbers are marked stale and dropped once too old.
    static func desktopFallback(into s: inout UsageSnapshot) {
        let url = ProcessInfo.processInfo.environment["AIDOCK_TEST_HISTORY"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = obj["samples"] as? [[String: Any]],
              let last = samples.max(by: { ($0["t"] as? Double ?? 0) < ($1["t"] as? Double ?? 0) }),
              let ms = last["t"] as? Double, let u = last["u"] as? [String: Any] else { return }
        let age = Date().timeIntervalSince(Date(timeIntervalSince1970: ms / 1000))
        // The desktop app only records now and then, so only trust a very recent sample.
        guard age < 30 * 60 else { return }
        s.fiveHour = (u["fh"] as? NSNumber)?.doubleValue
        s.weekly = (u["sd"] as? NSNumber)?.doubleValue
        if s.fiveHour != nil || s.weekly != nil { s.stale = true; s.asOf = Date(timeIntervalSince1970: ms / 1000) }
    }

    /// Last good API numbers first, then Claude desktop's own record.
    private static func loadFallbacks(into s: inout UsageSnapshot) {
        loadCache(into: &s)
        if s.fiveHour == nil && s.weekly == nil { desktopFallback(into: &s) }
    }

    private static func fetchPlan(into s: inout UsageSnapshot) {
        let env = ProcessInfo.processInfo.environment
        let now = Date()

        // Too soon since the last request, or told to back off: show cached numbers.
        if env["AIDOCK_USAGE_URL"] == nil {
            if let until = d.object(forKey: "PlanBackoffUntil") as? Date, until > now {
                loadFallbacks(into: &s)
                s.planError = "rate limited \(Int(until.timeIntervalSince(now) / 60) + 1)m"
                return
            }
            if let last = d.object(forKey: "PlanLastTry") as? Date, now.timeIntervalSince(last) < minInterval,
               let c = d.dictionary(forKey: "PlanCache"), c["at"] != nil {
                loadFallbacks(into: &s)
                s.planError = d.string(forKey: "PlanLastError")
                s.stale = s.planError != nil || s.stale
                return
            }
        }
        d.set(now, forKey: "PlanLastTry")

        func fail(_ msg: String, _ detail: String) {
            loadFallbacks(into: &s)
            s.planError = msg
            d.set(msg, forKey: "PlanLastError")
            log("plan usage: \(msg) — \(detail)")
        }

        var token = env["AIDOCK_TEST_TOKEN"]
        if token == nil {
            guard let raw = runSecurity(), let data = raw.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let oauth = json["claudeAiOauth"] as? [String: Any],
                  let t = oauth["accessToken"] as? String else {
                fail("sign in: Claude Code", "no Keychain item or unreadable (allow access when macOS asks)")
                return
            }
            token = t
            if let exp = oauth["expiresAt"] as? Double, Date(timeIntervalSince1970: exp / 1000) < now {
                fail("token expired: run claude CLI", "Keychain token is past its expiry; only the `claude` CLI refreshes it")
                return
            }
        }

        let url = URL(string: env["AIDOCK_USAGE_URL"] ?? "https://api.anthropic.com/api/oauth/usage")!
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token!)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("AIDock/1.0", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        let sem = DispatchSemaphore(value: 0)
        var body: Data?, resp: HTTPURLResponse?, netError: Error?
        URLSession.shared.dataTask(with: req) { dd, r, e in
            body = dd; resp = r as? HTTPURLResponse; netError = e; sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + 20) == .timedOut { fail("timed out", "no response in 20s"); return }

        guard let resp = resp else { fail("offline", netError?.localizedDescription ?? "no response"); return }
        let status = resp.statusCode
        let snippet = String(data: (body ?? Data()).prefix(200), encoding: .utf8) ?? ""

        switch status {
        case 200: break
        case 401: fail("token expired: run claude CLI", "HTTP 401 \(snippet)"); return
        case 403: fail("no access (403)", "HTTP 403 \(snippet)"); return
        case 429:
            let wait = Double(resp.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 600
            d.set(Date().addingTimeInterval(min(max(wait, 60), 3600)), forKey: "PlanBackoffUntil")
            fail("rate limited", "HTTP 429 retry-after \(Int(wait))s")
            return
        default: fail("http \(status)", snippet); return
        }

        guard let b = body, let obj = try? JSONSerialization.jsonObject(with: b) as? [String: Any] else {
            fail("bad data", "not JSON: \(snippet)"); return
        }
        func window(_ key: String) -> (Double?, Date?) {
            guard let w = obj[key] as? [String: Any] else { return (nil, nil) }
            var reset: Date?
            if let r = w["resets_at"] as? String {
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                reset = f.date(from: r) ?? ISO8601DateFormatter().date(from: r)
            }
            return ((w["utilization"] as? NSNumber)?.doubleValue, reset)   // already a percentage
        }
        let (five, fiveReset) = window("five_hour")
        let (week, _) = window("seven_day")
        guard five != nil || week != nil else {
            fail("no plan data", "keys: \(obj.keys.sorted().joined(separator: ","))"); return
        }
        s.fiveHour = five; s.weekly = week; s.fiveHourReset = fiveReset
        d.set(["five": five as Any, "week": week as Any, "reset": fiveReset as Any, "at": Date()].compactMapValues { $0 },
              forKey: "PlanCache")
        d.removeObject(forKey: "PlanBackoffUntil"); d.removeObject(forKey: "PlanLastError")
        log("plan usage ok: 5h=\(five.map { "\($0)" } ?? "-") 7d=\(week.map { "\($0)" } ?? "-")")
    }

    private static func runSecurity() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sums today's tokens from Claude Code transcripts (files touched today only).
    private static func scanClaudeCodeLogs(into s: inout UsageSnapshot) {
        let fm = FileManager.default
        let root = ProcessInfo.processInfo.environment["AIDOCK_TEST_CLAUDE_LOGS"].map { URL(fileURLWithPath: $0) }
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                     options: [.skipsHiddenFiles]) else { return }
        let cal = Calendar.current
        let startOfDay = cal.startOfDay(for: Date())
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var seen = Set<String>()
        var total = 0
        var latest: (Date, String)?

        for case let url as URL in en where url.pathExtension == "jsonl" {
            guard let mod = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  mod >= startOfDay,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") where line.contains("\"usage\"") {
                guard let d = line.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let ts = o["timestamp"] as? String, let date = iso.date(from: ts), date >= startOfDay,
                      let msg = o["message"] as? [String: Any],
                      let u = msg["usage"] as? [String: Any] else { continue }
                let key = (msg["id"] as? String) ?? (o["requestId"] as? String) ?? (o["uuid"] as? String) ?? UUID().uuidString
                guard seen.insert(key).inserted else { continue }
                for k in ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"] {
                    total += (u[k] as? Int) ?? 0
                }
                if let m = msg["model"] as? String, latest == nil || date > latest!.0 { latest = (date, m) }
            }
        }
        s.todayTokens = total
        s.todayModel = latest?.1
    }
}

private func ageText(_ d: Date) -> String {
    let m = Int(max(0, Date().timeIntervalSince(d)) / 60)
    if m < 60 { return "\(m)M" }
    if m < 48 * 60 { return "\(m / 60)H" }
    return "\(m / 1440)D"
}

private func resetText(_ d: Date) -> String {
    let m = Int(max(0, d.timeIntervalSinceNow) / 60)
    if m < 120 { return "\(m)M" }
    if m < 48 * 60 { return "\(m / 60)H" }
    return "\(m / 1440)D"
}

private func compact(_ n: Int) -> String {
    switch n {
    case 1_000_000_000...: return String(format: "%.1fB", Double(n) / 1e9)
    case 10_000_000...: return String(format: "%.0fM", Double(n) / 1e6)
    case 1_000_000...: return String(format: "%.1fM", Double(n) / 1e6)
    case 1_000...: return String(format: "%.0fk", Double(n) / 1e3)
    default: return "\(n)"
    }
}

// MARK: - Accessibility: drive each app's model menu

private enum ModelSwitcher {

    static var trusted: Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static func select(_ choice: String, in app: AIApp, done: @escaping (Bool, String?) -> Void) {
        guard trusted else { done(false, "Allow Pock in Accessibility"); return }
        app.bringToFront { running in
            guard let pid = running?.processIdentifier else { done(false, "\(app.displayName) not installed"); return }
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = perform(choice, pid: pid, hints: app.buttonHints)
                DispatchQueue.main.async { done(ok, ok ? nil : "model menu not found") }
            }
        }
    }

    private static func perform(_ choice: String, pid: pid_t, hints: [String]) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        // Electron apps (Claude desktop) only expose their tree when asked.
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.25)

        let window = attr(appEl, kAXFocusedWindowAttribute) ?? attr(appEl, kAXMainWindowAttribute) ?? appEl
        let buttonRoles: Set<String> = ["AXButton", "AXPopUpButton", "AXMenuButton"]

        // 1. Find the model-picker button.
        guard let button = bfs(window, limit: 6000, where: { el in
            guard let role = string(el, kAXRoleAttribute), buttonRoles.contains(role) else { return false }
            let label = labelOf(el).lowercased()
            return !label.isEmpty && label.count < 60 && hints.contains { label.contains($0.lowercased()) }
        }) else { return false }

        // Already on the requested model?
        if labelOf(button).lowercased().contains(choice.lowercased()) { return true }

        AXUIElementPerformAction(button, kAXPressAction as CFString)

        // 2. Find the menu item (menus/popovers can appear anywhere in the app's tree).
        let itemRoles: Set<String> = ["AXMenuItem", "AXButton", "AXRadioButton", "AXMenuButton", "AXCell", "AXStaticText", "AXRow", "AXGroup"]
        let needle = choice.lowercased()
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.2)
            if let item = bfs(appEl, limit: 12000, where: { el in
                guard !CFEqual(el, button), let role = string(el, kAXRoleAttribute), itemRoles.contains(role) else { return false }
                let label = labelOf(el).lowercased()
                return !label.isEmpty && label.count < 80 && (label == needle || label.hasPrefix(needle) || label.contains(needle))
            }) {
                if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return true }
                // Static text inside a clickable row: press the nearest pressable ancestor.
                var cur: AXUIElement? = attr(item, kAXParentAttribute)
                for _ in 0..<4 {
                    guard let c = cur else { break }
                    if AXUIElementPerformAction(c, kAXPressAction as CFString) == .success { return true }
                    cur = attr(c, kAXParentAttribute)
                }
            }
        }
        // Close the menu we opened.
        AXUIElementPerformAction(button, kAXCancelAction as CFString)
        return false
    }

    // AX helpers
    fileprivate static func attr(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let val = v,
              CFGetTypeID(val) == AXUIElementGetTypeID() else { return nil }
        return (val as! AXUIElement)
    }
    fileprivate static func string(_ el: AXUIElement, _ name: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? String
    }
    fileprivate static func children(_ el: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }
    fileprivate static func labelOf(_ el: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { string(el, $0) }
            .first { !$0.isEmpty } ?? ""
    }
    private static func bfs(_ root: AXUIElement, limit: Int, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [root]
        var i = 0
        while i < queue.count && i < limit {
            let el = queue[i]; i += 1
            if match(el) { return el }
            queue.append(contentsOf: children(el))
        }
        return nil
    }
}

// MARK: - Reading Claude's own Usage screen (Settings → Usage)

/// Brings up Claude desktop's Settings → Usage page, reads the percentages by their labels
/// ("Current session", "This week"), and saves them where the widget already looks for plan limits.
/// What it saw is written to ~/Library/Logs/AIDock-usage-screen.txt so a layout change can be diagnosed.
private enum ClaudeUsageScreen {
    struct Reading { var five: Double?; var week: Double?; var fiveReset: Date?; var weekReset: Date? }

    // MARK: Parsing (pure; tested)

    static func percent(_ t: String) -> Double? {
        guard let re = try? NSRegularExpression(pattern: #"^\s*(\d{1,3}(?:\.\d+)?)\s*%"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r = Range(m.range(at: 1), in: t) else { return nil }
        return Double(t[r])
    }

    /// "Resets at 4:30 AM", "Resets Sunday 3:30 PM", "Resets in 2 hr 14 min"
    static func parseReset(_ t: String, now: Date = Date()) -> Date? {
        let l = t.lowercased()
        let cal = Calendar.current
        if let re = try? NSRegularExpression(pattern: #"in\s+(?:(\d+)\s*h\w*)?\s*(?:(\d+)\s*m\w*)?"#),
           let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)), m.range.length > 3 {
            func g(_ i: Int) -> Int { Range(m.range(at: i), in: l).flatMap { Int(l[$0]) } ?? 0 }
            let secs = g(1) * 3600 + g(2) * 60
            if secs > 0 { return now.addingTimeInterval(TimeInterval(secs)) }
        }
        guard let re = try? NSRegularExpression(pattern: #"(\d{1,2}):(\d{2})\s*(am|pm)"#),
              let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
              let hr = Range(m.range(at: 1), in: l).flatMap({ Int(l[$0]) }),
              let mn = Range(m.range(at: 2), in: l).flatMap({ Int(l[$0]) }),
              let ap = Range(m.range(at: 3), in: l).map({ String(l[$0]) }) else { return nil }
        var h = hr % 12; if ap == "pm" { h += 12 }
        var dc = DateComponents(hour: h, minute: mn, second: 0)
        let days = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        if let i = days.firstIndex(where: { l.contains($0) }) { dc.weekday = i + 1 }
        return cal.nextDate(after: now, matching: dc, matchingPolicy: .nextTime)
    }

    /// `texts` are the labels on screen in reading order.
    static func parse(_ texts: [String], now: Date = Date()) -> Reading? {
        var r = Reading(); var section = 0; var got = false
        for raw in texts {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines), l = t.lowercased()
            if l == "current session" { section = 1; continue }
            if l == "this week" || (l.hasPrefix("this week") && l.count <= 12) { section = 2; continue }
            if l.hasPrefix("resets") {
                let d = parseReset(t, now: now)
                if section == 1, r.fiveReset == nil { r.fiveReset = d }
                if section == 2, r.weekReset == nil { r.weekReset = d }
                continue
            }
            if let p = percent(t) {
                if section == 1, r.five == nil { r.five = p; got = true }
                else if section == 2, r.week == nil { r.week = p; got = true }
            }
        }
        return got ? r : nil
    }

    // MARK: Walking the window

    private static func windows(_ app: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success else { return [] }
        return (v as? [AXUIElement]) ?? []
    }

    /// Every labelled element, document order.
    private static func walk(_ root: AXUIElement, limit: Int = 8000) -> [(el: AXUIElement, role: String, label: String)] {
        var out: [(AXUIElement, String, String)] = []; var n = 0
        func go(_ e: AXUIElement) {
            guard n < limit else { return }; n += 1
            let role = ModelSwitcher.string(e, kAXRoleAttribute) ?? ""
            let label = ModelSwitcher.labelOf(e)
            if !label.isEmpty { out.append((e, role, label)) }
            for c in ModelSwitcher.children(e) { go(c) }
        }
        go(root)
        return out
    }

    private static func allLabels(_ pid: pid_t) -> [(el: AXUIElement, role: String, label: String)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return windows(app).flatMap { walk($0) }
    }

    private static func click(_ el: AXUIElement) {
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return }
        var pos = CGPoint.zero, size = CGSize.zero, v: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &v) == .success, let a = v { AXValueGetValue(a as! AXValue, .cgPoint, &pos) }
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success, let a = v { AXValueGetValue(a as! AXValue, .cgSize, &size) }
        guard size.width > 0 else { return }
        let p = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        for t in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
    }

    private static func key(_ code: CGKeyCode, command: Bool = false) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            if command { e?.flags = .maskCommand }
            e?.post(tap: .cghidEventTap)
        }
    }

    private static func dump(_ labels: [String], note: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/AIDock-usage-screen.txt")
        let text = "# \(ISO8601DateFormatter().string(from: Date())) \(note)\n" + labels.prefix(400).joined(separator: "\n") + "\n"
        try? text.data(using: .utf8)?.write(to: url)
    }

    // MARK: Sync

    static var statusFileURL: URL {
        ProcessInfo.processInfo.environment["AIDOCK_TEST_STATUSFILE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AIDock/claude-rate-limits.json")
    }

    private static func save(_ r: Reading) {
        func w(_ pct: Double?, _ reset: Date?) -> [String: Any]? {
            guard let pct = pct else { return nil }
            var d: [String: Any] = ["used_percentage": pct]
            if let reset = reset { d["resets_at"] = Int(reset.timeIntervalSince1970) }
            return d
        }
        var rl: [String: Any] = [:]
        if let f = w(r.five, r.fiveReset) { rl["five_hour"] = f }
        if let k = w(r.week, r.weekReset) { rl["seven_day"] = k }
        let obj: [String: Any] = ["t": Int(Date().timeIntervalSince1970 * 1000), "source": "usage-screen", "rate_limits": rl]
        try? FileManager.default.createDirectory(at: statusFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: obj) { try? data.write(to: statusFileURL, options: .atomic) }
    }

    /// done(reading, nil) on success, or (nil, short reason).
    static func sync(done: @escaping (Reading?, String?) -> Void) {
        func finish(_ r: Reading?, _ err: String?) { DispatchQueue.main.async { done(r, err) } }

        // Test hook: parse a saved list of labels instead of touching the real app.
        if let path = ProcessInfo.processInfo.environment["AIDOCK_TEST_SCREEN_TEXTS"] {
            let texts = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String]) ?? []
            if let r = parse(texts) { save(r); finish(r, nil) } else { finish(nil, "usage not found") }
            return
        }
        guard ModelSwitcher.trusted else { finish(nil, "no accessibility"); return }
        let previous = NSWorkspace.shared.frontmostApplication

        AIApp.claude.bringToFront { running in
            guard let pid = running?.processIdentifier else { finish(nil, "claude not found"); return }
            DispatchQueue.global(qos: .userInitiated).async {
                func attempt() -> (Reading?, [String]) {
                    let labels = allLabels(pid).map { $0.label }
                    return (parse(labels), labels)
                }
                var (reading, labels) = attempt()
                var opened = false
                let before = windows(AXUIElementCreateApplication(pid)).count

                if reading == nil {
                    opened = true
                    key(43, command: true)                                   // ⌘,  Settings
                    for _ in 0..<8 {
                        Thread.sleep(forTimeInterval: 0.6)
                        if let nav = allLabels(pid).first(where: { $0.label.lowercased() == "usage"
                            && ["AXButton", "AXRadioButton", "AXTab", "AXLink", "AXRow", "AXCell", "AXMenuItem", "AXStaticText", "AXGroup"].contains($0.role) }) {
                            click(nav.el)
                            Thread.sleep(forTimeInterval: 1.2)
                        }
                        (reading, labels) = attempt()
                        if reading != nil { break }
                    }
                }
                dump(labels, note: reading == nil ? "NOT FOUND" : "ok")

                if opened {                                                  // put things back
                    let app = AXUIElementCreateApplication(pid)
                    if windows(app).count > before,
                       let w = ModelSwitcher.attr(app, kAXFocusedWindowAttribute),
                       let close = ModelSwitcher.attr(w, kAXCloseButtonAttribute) {
                        AXUIElementPerformAction(close, kAXPressAction as CFString)
                    } else { key(53) }                                       // esc
                }
                DispatchQueue.main.async { previous?.activate() }

                if let r = reading { save(r); finish(r, nil) } else { finish(nil, "usage not found") }
            }
        }
    }
}

// MARK: - Keystrokes

private func sendCommandN(to app: AIApp) {
    app.bringToFront { running in
        guard running != nil else { return }
        let src = CGEventSource(stateID: .combinedSessionState)
        let nKey: CGKeyCode = 45
        let down = CGEvent(keyboardEventSource: src, virtualKey: nKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: nKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - Presenting a Touch Bar screen on top of Pock

/// Uses Pock's own `TouchBarHelper` (what PockKit's PKTouchBarController calls), falling back
/// to AppKit's system-modal Touch Bar API if the helper isn't there.
private enum TouchBarPresenter {
    private static var helper: NSObjectProtocol? {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Pock"
        let target = name.replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "(", with: "_").replacingOccurrences(of: ")", with: "_")
        return objc_getClass("\(target).TouchBarHelper") as? NSObjectProtocol
    }

    static func present(_ tb: NSTouchBar) {
        if let h = helper, h.responds(to: Selector(("presentOnTop:"))) {
            h.perform(Selector(("presentOnTop:")), with: tb)
            if h.responds(to: Selector(("hideCloseButtonIfNeeded"))) {
                h.perform(Selector(("hideCloseButtonIfNeeded")))
            }
            return
        }
        typealias Fn = @convention(c) (AnyClass, Selector, NSTouchBar, Int64, NSString?) -> Void
        let sel = Selector(("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"))
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(NSTouchBar.self, sel, tb, 1, nil)
    }

    static func dismiss(_ tb: NSTouchBar) {
        if let h = helper, h.responds(to: Selector(("dismissFromTop:"))) {
            h.perform(Selector(("dismissFromTop:")), with: tb)
            return
        }
        typealias Fn = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
        let sel = Selector(("dismissSystemModalTouchBar:"))
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        unsafeBitCast(method_getImplementation(m), to: Fn.self)(NSTouchBar.self, sel, tb)
    }
}

// MARK: - HUD style (green-phosphor fighter-jet look)

private enum HUD {
    static let green  = NSColor(srgbRed: 0.20, green: 1.00, blue: 0.40, alpha: 1)
    static let dim    = NSColor(srgbRed: 0.20, green: 1.00, blue: 0.40, alpha: 0.35)
    static let amber  = NSColor(srgbRed: 1.00, green: 0.72, blue: 0.10, alpha: 1)
    static let red    = NSColor(srgbRed: 1.00, green: 0.22, blue: 0.18, alpha: 1)
    static let black  = NSColor.black
    static let cyan   = NSColor(srgbRed: 0.35, green: 0.85, blue: 1.00, alpha: 1)

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .semibold) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }

    static func level(_ pct: Double?) -> NSColor {
        guard let p = pct else { return green }
        return p >= 90 ? red : p >= 70 ? amber : green
    }

    /// Draws text with a soft phosphor glow.
    static func text(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor = green,
                     weight: NSFont.Weight = .semibold, glow: Bool = true) {
        let shadow = NSShadow()
        shadow.shadowColor = color.withAlphaComponent(glow ? 0.9 : 0)
        shadow.shadowBlurRadius = glow ? 3 : 0
        shadow.shadowOffset = .zero
        (s as NSString).draw(at: p, withAttributes: [
            .font: font(size, weight), .foregroundColor: color, .shadow: shadow, .kern: 0.6,
        ])
    }

    static func width(_ s: String, size: CGFloat, weight: NSFont.Weight = .semibold) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: font(size, weight), .kern: 0.6]).width)
    }

    /// MFD-style corner brackets around a rect.
    static func brackets(_ r: NSRect, color: NSColor, len: CGFloat = 5) {
        let p = NSBezierPath()
        p.lineWidth = 1.2
        let (x0, y0, x1, y1) = (r.minX + 0.5, r.minY + 0.5, r.maxX - 0.5, r.maxY - 0.5)
        p.move(to: NSPoint(x: x0, y: y0 + len)); p.line(to: NSPoint(x: x0, y: y0)); p.line(to: NSPoint(x: x0 + len, y: y0))
        p.move(to: NSPoint(x: x1 - len, y: y0)); p.line(to: NSPoint(x: x1, y: y0)); p.line(to: NSPoint(x: x1, y: y0 + len))
        p.move(to: NSPoint(x: x1, y: y1 - len)); p.line(to: NSPoint(x: x1, y: y1)); p.line(to: NSPoint(x: x1 - len, y: y1))
        p.move(to: NSPoint(x: x0 + len, y: y1)); p.line(to: NSPoint(x: x0, y: y1)); p.line(to: NSPoint(x: x0, y: y1 - len))
        color.setStroke(); p.stroke()
    }

    /// Claude's starburst: twelve solid, tapered spokes.
    static func claudeMark(at c: NSPoint, radius R: CGFloat, color: NSColor, lineWidth: CGFloat = 1.7) {
        let lengths: [CGFloat] = [1.0, 0.84, 0.96, 0.8, 1.0, 0.86, 0.94, 0.8, 0.98, 0.85, 0.95, 0.82]
        let p = NSBezierPath()
        let base = R * 0.13 * (lineWidth / 1.7), tip = R * 0.065 * (lineWidth / 1.7)
        for (i, l) in lengths.enumerated() {
            let a = CGFloat(i) / CGFloat(lengths.count) * 2 * .pi - .pi / 2 + 0.13
            let d = NSPoint(x: cos(a), y: sin(a)), n = NSPoint(x: -sin(a), y: cos(a))
            let b = NSPoint(x: c.x + d.x * R * 0.1, y: c.y + d.y * R * 0.1)
            let t = NSPoint(x: c.x + d.x * R * l, y: c.y + d.y * R * l)
            p.move(to: NSPoint(x: b.x + n.x * base, y: b.y + n.y * base))
            p.line(to: NSPoint(x: t.x + n.x * tip, y: t.y + n.y * tip))
            p.line(to: NSPoint(x: t.x - n.x * tip, y: t.y - n.y * tip))
            p.line(to: NSPoint(x: b.x - n.x * base, y: b.y - n.y * base))
            p.close()
            p.appendOval(in: NSRect(x: t.x - tip, y: t.y - tip, width: tip * 2, height: tip * 2))
        }
        glow(color) { color.setFill(); p.fill() }
    }

    /// ChatGPT mark, simplified so it stays crisp at Touch Bar size: two interlocked hexagons.
    static func gptMark(at c: NSPoint, radius R: CGFloat, color: NSColor) {
        func hex(_ r: CGFloat, _ rot: CGFloat) -> NSBezierPath {
            let p = NSBezierPath()
            for k in 0..<6 {
                let a = rot + CGFloat(k) * .pi / 3
                let pt = NSPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
                k == 0 ? p.move(to: pt) : p.line(to: pt)
            }
            p.close()
            p.lineJoinStyle = .round
            p.lineWidth = 1.4
            return p
        }
        glow(color) {
            color.setStroke()
            hex(R * 0.95, 0).stroke()
            hex(R * 0.5, .pi / 6).stroke()
            let spokes = NSBezierPath()
            spokes.lineWidth = 1.1
            for k in 0..<6 {
                let a = CGFloat(k) * .pi / 3
                spokes.move(to: NSPoint(x: c.x + cos(a + .pi / 6) * R * 0.5, y: c.y + sin(a + .pi / 6) * R * 0.5))
                spokes.line(to: NSPoint(x: c.x + cos(a) * R * 0.95, y: c.y + sin(a) * R * 0.95))
            }
            spokes.stroke()
        }
    }

    // Robot palette: its own look, separate from the green cockpit theme.
    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
    static let orbTop      = rgb(1.00, 1.00, 1.00)
    static let orbBottom   = rgb(0.76, 0.78, 0.84)
    static let orbShade    = rgb(0.56, 0.59, 0.67)
    static let glassTop    = rgb(0.13, 0.14, 0.18)
    static let glassBottom = rgb(0.02, 0.02, 0.04)
    static let blush       = rgb(1.00, 0.52, 0.66)

    /// Forehead light: plan usage.
    static func botStatus(_ pct: Double?) -> NSColor {
        guard let p = pct else { return rgb(0.45, 0.95, 0.65) }
        return p >= 90 ? rgb(1.0, 0.36, 0.40) : p >= 70 ? rgb(1.0, 0.74, 0.30) : rgb(0.45, 0.95, 0.65)
    }

    /// Glow colour of the eyes and side caps for each mood.
    static func botAccent(_ m: BotMood) -> NSColor {
        switch m {
        case .normal:  return rgb(0.40, 0.78, 1.00)   // sky
        case .focus:   return rgb(1.00, 0.62, 0.28)   // ember
        case .rest:    return rgb(0.72, 0.60, 1.00)   // lilac
        case .sleepy:  return rgb(0.46, 0.56, 0.95)   // night
        case .worried: return rgb(1.00, 0.84, 0.30)   // yellow
        case .happy:   return rgb(0.40, 0.95, 0.66)   // mint
        case .sad:     return rgb(1.00, 0.42, 0.48)   // coral
        }
    }

    /// The dock mascot: a glossy white orb with a big black visor and two glowing eyes.
    /// No mouth: the eyes carry every expression. Side caps glow in the mood colour; a small
    /// forehead light shows plan usage. `fill` (0...1) is focus-timer progress (chin light bar).
    /// Drawn for a 46×30 key with y growing downward. `gaze` is -1...1 on each axis,
    /// `blink` 0 (open) ... 1 (shut), `t` is seconds for the looping bits.
    static func bot(in r: NSRect, color status: NSColor, gaze: CGPoint, blink: CGFloat,
                    mood: BotMood = .normal, fill: CGFloat? = nil, t: Double = 0, accent override: NSColor? = nil) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let shift = NSAffineTransform()
        switch mood {
        case .happy:  shift.translateX(by: 0, yBy: -CGFloat(abs(sin(t * 7))) * 1.4)
        case .sad:    shift.translateX(by: CGFloat(sin(t * 18)) * (t.truncatingRemainder(dividingBy: 2) < 0.6 ? 1.0 : 0), yBy: 0)
        case .sleepy: shift.translateX(by: 0, yBy: CGFloat(sin(t * 1.6)) * 0.4)
        default: break
        }
        shift.concat()

        let accent = override ?? botAccent(mood)
        let cx = r.midX
        let orb = NSRect(x: cx - 14.5, y: 1.6, width: 29, height: 27)
        let shell = NSBezierPath(roundedRect: orb, xRadius: 12.8, yRadius: 12.2)

        // side caps, glowing in the mood colour
        for side in [-1.0, 1.0] as [CGFloat] {
            let capR = NSRect(x: side < 0 ? orb.minX - 2.2 : orb.maxX - 1.3, y: 10.2, width: 3.5, height: 9.6)
            let cap = NSBezierPath(roundedRect: capR, xRadius: 1.75, yRadius: 1.75)
            glow(accent) {
                NSGradient(starting: accent.blended(withFraction: 0.45, of: .white)!, ending: accent.blended(withFraction: 0.25, of: .black)!)?
                    .draw(in: cap, angle: 90)
            }
        }

        // orb: soft mood-coloured halo, then glossy white shell
        NSGraphicsContext.saveGraphicsState()
        let halo = NSShadow(); halo.shadowColor = accent.withAlphaComponent(0.35); halo.shadowBlurRadius = 3; halo.shadowOffset = .zero; halo.set()
        orbBottom.setFill(); shell.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors: [orbTop, orbTop.blended(withFraction: 0.5, of: orbBottom)!, orbBottom],
                   atLocations: [0, 0.45, 1], colorSpace: .sRGB)?.draw(in: shell, angle: 90)
        NSGraphicsContext.saveGraphicsState()
        shell.addClip()
        // big soft highlight top-left, faint shade bottom-right
        NSGradient(starting: NSColor.white.withAlphaComponent(0.9), ending: NSColor.white.withAlphaComponent(0))?
            .draw(in: NSBezierPath(ovalIn: NSRect(x: orb.minX + 3, y: orb.minY + 0.8, width: 14, height: 7)), relativeCenterPosition: NSPoint(x: 0, y: 0))
        NSGradient(starting: orbShade.withAlphaComponent(0.22), ending: orbShade.withAlphaComponent(0))?
            .draw(in: NSBezierPath(ovalIn: NSRect(x: orb.minX - 4, y: orb.maxY - 9, width: orb.width + 8, height: 18)), relativeCenterPosition: NSPoint(x: 0, y: 0.6))
        NSGraphicsContext.restoreGraphicsState()

        // forehead light
        glow(status) {
            status.setFill()
            NSBezierPath(ovalIn: NSRect(x: cx - 1.2, y: 4.2, width: 2.4, height: 2.4)).fill()
        }

        // visor: a wide black capsule of glass
        let vr = NSRect(x: cx - 11.2, y: 8.6, width: 22.4, height: 14.2)
        let visor = NSBezierPath(roundedRect: vr, xRadius: 7.1, yRadius: 7.1)
        NSGraphicsContext.saveGraphicsState()
        let inset = NSShadow(); inset.shadowColor = NSColor.black.withAlphaComponent(0.35); inset.shadowBlurRadius = 1.2; inset.shadowOffset = NSSize(width: 0, height: -0.6); inset.set()
        NSGradient(starting: glassTop, ending: glassBottom)?.draw(in: visor, angle: 90)
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        visor.addClip()
        NSGradient(starting: NSColor.white.withAlphaComponent(0.13), ending: NSColor.white.withAlphaComponent(0))?
            .draw(in: NSBezierPath(ovalIn: NSRect(x: vr.minX + 1.5, y: vr.minY - 3, width: 11, height: 7)), relativeCenterPosition: NSPoint(x: 0, y: 0))
        NSGraphicsContext.restoreGraphicsState()

        // focus progress: a light bar on the chin
        if let f = fill {
            let track = NSRect(x: cx - 6.5, y: 24.6, width: 13, height: 1.2)
            orbShade.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: track, xRadius: 0.6, yRadius: 0.6).fill()
            let done = NSRect(x: track.minX, y: track.minY, width: max(1.2, track.width * max(0, min(1, f))), height: track.height)
            glow(accent) { accent.setFill(); NSBezierPath(roundedRect: done, xRadius: 0.6, yRadius: 0.6).fill() }
        }

        // --- eyes: bright cores with a coloured glow ---
        let core = accent.blended(withFraction: 0.6, of: .white)!
        let eyeY: CGFloat = vr.midY + gaze.y * 1.3
        func eyeX(_ side: CGFloat) -> CGFloat { cx + side * 4.9 + gaze.x * 2.0 }
        func stroke(_ p: NSBezierPath, _ w: CGFloat = 1.7) { p.lineWidth = w; p.lineCapStyle = .round; p.lineJoinStyle = .round; p.stroke() }
        func pill(_ side: CGFloat, scale: CGFloat = 1) {
            let w = 3.7 * scale, h = max(1.3, 6.2 * scale * (1 - blink))
            let rr = NSRect(x: eyeX(side) - w / 2, y: eyeY - h / 2, width: w, height: h)
            NSBezierPath(roundedRect: rr, xRadius: w / 2, yRadius: min(w / 2, h / 2)).fill()
        }
        /// Eye with a slanted lid: only the part below the line from (inner) to (outer) shows.
        func lidded(_ side: CGFloat, scale: CGFloat = 1, outer: CGFloat, inner: CGFloat) {
            let xi = eyeX(side) - side * 3.2, xo = eyeX(side) + side * 3.2
            let keep = NSBezierPath()
            keep.move(to: NSPoint(x: xi, y: eyeY + inner)); keep.line(to: NSPoint(x: xo, y: eyeY + outer))
            keep.line(to: NSPoint(x: xo, y: eyeY + 8)); keep.line(to: NSPoint(x: xi, y: eyeY + 8)); keep.close()
            NSGraphicsContext.saveGraphicsState(); keep.addClip(); pill(side, scale: scale); NSGraphicsContext.restoreGraphicsState()
        }
        func arc(_ side: CGFloat, up: Bool, w: CGFloat = 2.8) {
            let x = eyeX(side), y0 = eyeY + (up ? 1.5 : -0.7)
            let p = NSBezierPath()
            p.move(to: NSPoint(x: x - w, y: y0))
            p.curve(to: NSPoint(x: x + w, y: y0),
                    controlPoint1: NSPoint(x: x - w * 0.6, y: y0 + (up ? -3.9 : 3.0)),
                    controlPoint2: NSPoint(x: x + w * 0.6, y: y0 + (up ? -3.9 : 3.0)))
            stroke(p)
        }
        func cheeks() {
            blush.withAlphaComponent(0.55).setFill()
            for side in [-1.0, 1.0] as [CGFloat] {
                NSBezierPath(ovalIn: NSRect(x: cx + side * 7.6 - 1.6, y: eyeY + 3.3, width: 3.2, height: 1.6)).fill()
            }
            core.setFill(); core.setStroke()
        }

        NSGraphicsContext.saveGraphicsState()
        visor.addClip()
        glow(accent) {
            core.setFill(); core.setStroke()
            switch mood {
            case .normal:
                pill(-1); pill(1)
            case .focus:
                lidded(-1, outer: -3.4, inner: -0.8); lidded(1, outer: -3.4, inner: -0.8)
            case .worried:
                lidded(-1, scale: 0.9, outer: -0.6, inner: -3.2); lidded(1, scale: 0.9, outer: -0.6, inner: -3.2)
            case .sleepy:
                arc(-1, up: false, w: 2.5); arc(1, up: false, w: 2.5)
            case .rest:
                arc(-1, up: false); arc(1, up: false); cheeks()
            case .happy:
                arc(-1, up: true); arc(1, up: true); cheeks()
            case .sad:
                for side in [-1.0, 1.0] as [CGFloat] {
                    let x = eyeX(side), p = NSBezierPath()
                    p.move(to: NSPoint(x: x + side * 2.1, y: eyeY - 2.3))
                    p.line(to: NSPoint(x: x - side * 1.9, y: eyeY))
                    p.line(to: NSPoint(x: x + side * 2.1, y: eyeY + 2.3))
                    stroke(p)
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        // extras outside the orb
        if mood == .sleepy {
            for k in 0..<2 {
                let ph = CGFloat(((t * 0.45) + Double(k) * 0.5).truncatingRemainder(dividingBy: 1))
                text("z", at: NSPoint(x: orb.maxX + 0.5 + ph * 2.5, y: 6 - ph * 7), size: 5.5 + ph * 3,
                     color: orbTop.withAlphaComponent(1 - ph), glow: false)
            }
        }
        if mood == .worried {
            let dy = CGFloat((t * 0.8).truncatingRemainder(dividingBy: 1)) * 4
            let d = NSBezierPath()
            let dx = orb.maxX + 2.6, top0: CGFloat = 1.5 + dy
            d.move(to: NSPoint(x: dx, y: top0))
            d.curve(to: NSPoint(x: dx, y: top0 + 4.6), controlPoint1: NSPoint(x: dx + 2.3, y: top0 + 2.8), controlPoint2: NSPoint(x: dx + 1.9, y: top0 + 4.6))
            d.curve(to: NSPoint(x: dx, y: top0), controlPoint1: NSPoint(x: dx - 1.9, y: top0 + 4.6), controlPoint2: NSPoint(x: dx - 2.3, y: top0 + 2.8))
            rgb(0.60, 0.85, 1.0, 1 - dy / 6).setFill(); d.fill()
        }
    }

    static func glow(_ color: NSColor, _ draw: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let s = NSShadow()
        s.shadowColor = color.withAlphaComponent(0.8)
        s.shadowBlurRadius = 2.5
        s.shadowOffset = .zero
        s.set()
        draw()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Faint CRT scanlines.
    static func scanlines(_ r: NSRect) {
        NSColor.black.withAlphaComponent(0.16).setFill()
        var y = r.minY
        while y < r.maxY { NSRect(x: r.minX, y: y, width: r.width, height: 1).fill(); y += 3 }
    }

    /// Segmented bar gauge: ▮▮▮▮▯▯▯▯
    static func gauge(_ pct: Double?, in r: NSRect, segments: Int = 10, color: NSColor) {
        let gap: CGFloat = 1.5
        let w = (r.width - gap * CGFloat(segments - 1)) / CGFloat(segments)
        let lit = Int(((pct ?? 0) / 100 * Double(segments)).rounded(.up))
        for i in 0..<segments {
            let seg = NSRect(x: r.minX + CGFloat(i) * (w + gap), y: r.minY, width: w, height: r.height)
            if i < lit { color.setFill(); seg.fill() }
            else { color.withAlphaComponent(0.25).setStroke(); NSBezierPath(rect: seg.insetBy(dx: 0.5, dy: 0.5)).stroke() }
        }
    }
}

/// A Touch Bar key drawn entirely by hand (keeps NSButton's touch handling).
private final class HUDKey: NSButton {
    var width: CGFloat
    var painter: (NSRect, Bool) -> Void   // (bounds, pressed)
    var framed = true
    var frameColor = HUD.green

    init(width: CGFloat, painter: @escaping (NSRect, Bool) -> Void) {
        self.width = width
        self.painter = painter
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: width, height: 30) }
    /// y grows downward, so layouts below are written top-to-bottom.
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        HUD.black.setFill(); r.fill()
        let pressed = isHighlighted
        if pressed { frameColor.withAlphaComponent(0.22).setFill(); r.insetBy(dx: 1, dy: 1).fill() }
        if framed { HUD.brackets(r.insetBy(dx: 0.5, dy: 0.5), color: frameColor.withAlphaComponent(pressed ? 1 : 0.75)) }
        painter(r, pressed)
        if framed { HUD.scanlines(r) }      // keep the unframed robot key clean
    }
}

enum BotMood: String { case normal, focus, rest, sleepy, worried, happy, sad }

// MARK: - Sensors

enum Sensors {
    /// Seconds since the last keyboard / mouse / trackpad input. No permission needed.
    static func idleSeconds() -> Double {
        if let s = ProcessInfo.processInfo.environment["AIDOCK_TEST_IDLE"].flatMap(Double.init) { return s }
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    private static var last: (busy: UInt64, total: UInt64)?
    /// Whole-machine CPU load (0...1) since the previous call.
    static func cpuLoad() -> Double? {
        if let s = ProcessInfo.processInfo.environment["AIDOCK_TEST_CPU"].flatMap(Double.init) { return s }
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        let total = busy + UInt64(t.2)
        defer { last = (busy, total) }
        guard let l = last, total > l.total else { return nil }
        return Double(busy - l.busy) / Double(total - l.total)
    }
}

// MARK: - Widget

@objc(AIDockWidget)
public final class AIDockWidget: NSObject, PKWidget, NSTouchBarDelegate {

    public static var identifier: String = kBundleID
    public var customizationLabel: String = "AI Dock"
    public var view: NSView!

    public var imageForCustomization: NSImage {
        let img = NSImage(size: NSSize(width: 60, height: 30), flipped: false) { r in
            HUD.black.setFill(); r.fill()
            // the bot is drawn top-down; this image isn't flipped, so flip it here
            let flip = NSAffineTransform(); flip.translateX(by: 0, yBy: r.height); flip.scaleX(by: 1, yBy: -1); flip.concat()
            HUD.bot(in: r, color: HUD.botStatus(nil), gaze: .zero, blink: 0)
            return true
        }
        return img
    }

    /// The dock only ever holds this one fixed-width key. Changing the dock widget's width
    /// makes the Touch Bar hide neighbouring widgets, and Pock's Status widget crashes Pock
    /// when that happens, so the full panel opens as its own Touch Bar screen instead.
    private let dock = NSStackView()
    private var launcher: HUDKey!
    /// Contents of the full-screen panel (shown on its own Touch Bar on top of Pock's).
    private let stack = NSStackView()
    private var overlay: NSTouchBar?
    private static let panelItem = NSTouchBarItem.Identifier("io.github.crew-12-to-moon.aidock.panel")
    private var timer: Timer?
    private var blinkTimer: Timer?
    private var blinkOn = true
    private var usage = UsageSnapshot()
    private var pickerFor: AIApp?
    private var expanded: Bool { overlay != nil }
    /// Shown in place of the plan numbers while syncing / after a failed sync ("headline: detail").
    private var syncMessage: String?
    private var syncing = false
    private var botTimer: Timer?
    private var gaze = CGPoint.zero
    private var gazeTarget = CGPoint.zero
    private var eyeBlink: CGFloat = 0
    private var nextGlance = Date()
    private var nextBlink = Date().addingTimeInterval(2)
    private var blinkStarted = Date.distantPast
    private var status: [AIApp: (text: String, color: NSColor)] = [:]
    // pet
    private var mood: BotMood = .normal
    private var flash: (mood: BotMood, until: Date)?
    private var cpuHigh = false
    private var cpuStreak = 0
    private var idle: Double = 0
    private var lastSense = Date.distantPast
    private let born = Date()
    /// Focus-widget state, read every couple of seconds (the Focus widget runs the timer).
    private var pomo = Pomodoro.load()
    /// The live widget, for the Darwin-notification callback (a C function can't capture self).
    fileprivate static weak var live: AIDockWidget?
    private var observers: [NSObjectProtocol] = []

    public required override init() {
        super.init()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.wantsLayer = true
        stack.layer?.backgroundColor = NSColor.black.cgColor
        stack.setHuggingPriority(.required, for: .horizontal)

        dock.orientation = .horizontal
        dock.alignment = .centerY
        launcher = launcherKey()
        dock.addArrangedSubview(launcher)
        view = dock

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.rebuild() })
        }
        rebuildNow()
        refreshUsage()
        startBot()

        // Build results from any script:  notifyutil -p aidock.build.ok   /   aidock.build.fail
        Self.live = self
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in ["aidock.build.ok", "aidock.build.fail", "aidock.happy", "aidock.sad"] {
            CFNotificationCenterAddObserver(center, Unmanaged.passUnretained(self).toOpaque(), { _, _, name, _, _ in
                let n = (name?.rawValue as String?) ?? ""
                DispatchQueue.main.async {
                    AIDockWidget.live?.react(n.hasSuffix(".ok") || n.hasSuffix("happy") ? .happy : .sad)
                }
            }, name as CFString, nil, .deliverImmediately)
        }

    }

    deinit {
        timer?.invalidate(); blinkTimer?.invalidate(); botTimer?.invalidate()
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
        if let o = overlay { TouchBarPresenter.dismiss(o) }
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    public func prepareForCustomization() { timer?.invalidate(); blinkTimer?.invalidate(); stopBot() }

    public func viewWillAppear() {
        refreshUsage()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Settings.refreshSeconds, repeats: true) { [weak self] _ in
            self?.refreshUsage()
        }
        updateBlink()
        startBot()
    }

    public func viewDidDisappear() { timer?.invalidate(); timer = nil; blinkTimer?.invalidate(); blinkTimer = nil; stopBot() }

    // MARK: Data

    private func refreshUsage() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let s = UsageFetcher.fetch()
            DispatchQueue.main.async { self?.usage = s; self?.rebuild(); self?.updateBlink() }
        }
    }

    /// Blink the gauge like a master-caution lamp when you're near a limit.
    private func updateBlink() {
        let caution = max(usage.fiveHour ?? 0, usage.weekly ?? 0) >= 90
        if caution, blinkTimer == nil {
            blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.blinkOn.toggle()
                self.launcher.needsDisplay = true
                self.stack.arrangedSubviews.forEach { $0.needsDisplay = true }
            }
        } else if !caution {
            blinkTimer?.invalidate(); blinkTimer = nil; blinkOn = true
        }
    }

    // MARK: UI

    /// Rebuilds are deferred and coalesced. Never swap views out synchronously: a tap's
    /// action runs while the Touch Bar is still tracking that key, and removing it there
    /// makes AppKit throw during the next display pass, which kills Pock.
    private var rebuildPending = false
    /// Keys from the previous layout, kept alive until the next rebuild.
    private var retired: [NSView] = []

    private func rebuild() {
        guard !rebuildPending else { return }
        rebuildPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self else { return }
            self.rebuildPending = false
            self.rebuildNow()
        }
    }

    private func rebuildNow() {
        // The dock key only repaints, never resizes.
        launcher.frameColor = HUD.level([usage.fiveHour, usage.weekly].compactMap { $0 }.max())
        launcher.needsDisplay = true
        guard expanded else { return }
        retired = stack.arrangedSubviews
        for v in retired {
            (v as? NSButton)?.target = nil
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        actions = actions.filter { $0.key == ObjectIdentifier(launcher) }

        if let app = pickerFor {
            stack.addArrangedSubview(labelKey("◄ RTN", color: HUD.amber) { [weak self] in
                self?.pickerFor = nil; self?.rebuild()
            })
            stack.addArrangedSubview(markTag(app))
            for m in app.models {
                stack.addArrangedSubview(optionKey(m.uppercased(), selected: Settings.lastModel(app) == m) { [weak self] in
                    self?.choose(m, for: app)
                })
            }
            return
        }

        stack.addArrangedSubview(labelKey("EXIT", color: HUD.amber) { [weak self] in self?.closePanel() })
        for (i, app) in AIApp.allCases.enumerated() {
            if i > 0 { stack.addArrangedSubview(divider()) }
            stack.addArrangedSubview(appKey(app))
            if app == .claude { stack.addArrangedSubview(gaugeKey()) }
            if app == .chatgpt { stack.addArrangedSubview(gptGaugeKey()) }
            if let s = status[app] {
                stack.addArrangedSubview(fieldKey("MODEL", s.text, color: s.color) {})
            } else {
                let m = (Settings.lastModel(app) ?? "SELECT").uppercased()
                stack.addArrangedSubview(fieldKey("MODEL", m, color: Settings.lastModel(app) == nil ? HUD.dim : HUD.green,
                                                  chevron: true) { [weak self] in self?.pickerFor = app; self?.rebuild() })
            }
            stack.addArrangedSubview(newKey { sendCommandN(to: app) })
        }
    }

    // MARK: Keys

    /// Collapsed launcher: the robot. It takes the colour of your highest plan usage
    /// (green / amber / red, blinking at 90%+). Only repaints; never changes size.
    private func launcherKey() -> HUDKey {
        let k = HUDKey(width: 46) { [weak self] r, _ in
            let worst = [self?.usage.fiveHour, self?.usage.weekly].compactMap { $0 }.max()
            let lit = (worst ?? 0) < 90 || (self?.blinkOn ?? true)
            guard let self = self else { return }
            let c = lit ? HUD.botStatus(worst) : HUD.botStatus(worst).withAlphaComponent(0.25)
            let fill: CGFloat? = self.pomo.phase == .idle ? nil
                : CGFloat(self.pomo.phase == .rest ? 1 - self.pomo.progress : self.pomo.progress)
            HUD.bot(in: r, color: c, gaze: self.gaze, blink: self.eyeBlink, mood: self.mood, fill: fill,
                    t: Date().timeIntervalSince(self.born), accent: self.pomo.paused ? HUD.amber : nil)
        }
        k.framed = false
        return wire(k) { [weak self] in self?.openPanel() }
    }

    // MARK: Robot animation

    private func startBot() {
        guard botTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.animateBot() }
        t.tolerance = 0.02
        RunLoop.main.add(t, forMode: .common)
        botTimer = t
    }

    private func stopBot() { botTimer?.invalidate(); botTimer = nil }

    /// What the robot feels right now. Short reactions win, then a busy CPU, the focus
    /// timer, and finally falling asleep when you've been away for a while.
    private func currentMood() -> BotMood {
        if let m = ProcessInfo.processInfo.environment["AIDOCK_TEST_MOOD"].flatMap(BotMood.init) { return m }
        if let f = flash, f.until > Date() { return f.mood }
        if cpuHigh { return .worried }
        if pomo.phase == .focus && !pomo.paused { return .focus }
        if pomo.phase == .rest { return .rest }
        if idle > Settings.d.double(forKey: "SleepAfterSeconds").nonZero(or: 180) { return .sleepy }
        return .normal
    }

    /// Show a reaction for a few seconds (build result, finished session, …).
    fileprivate func react(_ m: BotMood, seconds: TimeInterval = 5) {
        flash = (m, Date().addingTimeInterval(seconds))
        launcher.needsDisplay = true
    }

    /// Eyes glance around and blink; the face follows the mood.
    private func animateBot() {
        let now = Date()
        if now.timeIntervalSince(lastSense) >= 2 {
            lastSense = now
            idle = Sensors.idleSeconds()
            pomo = Pomodoro.load()
            if let load = Sensors.cpuLoad() {
                // worried after ~6 s above 85 %, calm again below 60 %
                cpuStreak = load >= 0.85 ? cpuStreak + 1 : 0
                if cpuStreak >= 3 { cpuHigh = true } else if load < 0.6 { cpuHigh = false }
            }
        }
        let newMood = currentMood()
        let moodChanged = newMood != mood
        mood = newMood

        if now >= nextGlance {
            let spots: [CGPoint]
            switch mood {
            case .focus:   spots = [CGPoint(x: 0, y: 0.7), CGPoint(x: -0.4, y: 0.7), CGPoint(x: 0.4, y: 0.7), .zero]
            case .worried: spots = [CGPoint(x: -1, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: -1, y: -0.6), CGPoint(x: 1, y: -0.6)]
            default:       spots = [.zero, CGPoint(x: -1, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: -0.8, y: -0.8),
                                    CGPoint(x: 0.8, y: -0.8), CGPoint(x: 0, y: 0.8), .zero]
            }
            gazeTarget = spots.randomElement()!
            nextGlance = now.addingTimeInterval(mood == .worried ? .random(in: 0.25...0.6)
                                                : mood == .focus ? .random(in: 2.5...5) : .random(in: 0.6...2.0))
        }
        if now >= nextBlink {
            blinkStarted = now
            nextBlink = now.addingTimeInterval(.random(in: 2.5...6))
        }
        let t = now.timeIntervalSince(blinkStarted)
        let blink = t < 0.22 ? CGFloat(1 - abs(t / 0.11 - 1)) : 0
        var g = CGPoint(x: gaze.x + (gazeTarget.x - gaze.x) * 0.4, y: gaze.y + (gazeTarget.y - gaze.y) * 0.4)
        if abs(g.x - gazeTarget.x) < 0.04 && abs(g.y - gazeTarget.y) < 0.04 { g = gazeTarget }
        // Moods with moving parts (Zzz, hopping, sweat, pulsing antenna) repaint every frame;
        // otherwise repaint only when the eyes actually moved.
        let animated: Set<BotMood> = [.sleepy, .happy, .sad, .worried, .focus, .rest]
        guard moodChanged || animated.contains(mood) || g != gaze || blink != eyeBlink else { return }
        gaze = g; eyeBlink = blink
        launcher.needsDisplay = true
    }

    // MARK: Full-screen panel

    private func openPanel() {
        guard overlay == nil else { return }
        // Present after the tap finishes, not inside it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, self.overlay == nil else { return }
            let tb = NSTouchBar()
            tb.delegate = self
            tb.defaultItemIdentifiers = [Self.panelItem]
            self.overlay = tb
            self.pickerFor = nil
            self.rebuildNow()
            TouchBarPresenter.present(tb)
            self.refreshUsage()
        }
    }

    private func closePanel() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, let tb = self.overlay else { return }
            TouchBarPresenter.dismiss(tb)
            self.overlay = nil
            self.pickerFor = nil
            self.startBot()                  // the dock key is visible again
        }
    }

    public func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard identifier == Self.panelItem else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        item.view = stack
        return item
    }

    private var actions: [ObjectIdentifier: () -> Void] = [:]

    private func wire(_ k: HUDKey, _ action: @escaping () -> Void) -> HUDKey {
        k.target = self
        k.action = #selector(tapped(_:))
        actions[ObjectIdentifier(k)] = action
        return k
    }

    @objc private func tapped(_ sender: NSButton) {
        guard let action = actions[ObjectIdentifier(sender)] else { return }
        action()
    }

    /// App key: the app's mark (bright when running, dim when not) with a status lamp.
    private func appKey(_ app: AIApp) -> HUDKey {
        let on = app.running != nil
        return wire(HUDKey(width: 40) { r, _ in
            let c = on ? HUD.green : HUD.dim
            let centre = NSPoint(x: r.midX, y: r.midY - 1)
            if app == .claude { HUD.claudeMark(at: centre, radius: 9, color: c) }
            else { HUD.gptMark(at: centre, radius: 9, color: c) }
            let lamp = NSRect(x: r.maxX - 9, y: r.maxY - 8, width: 4, height: 4)
            if on { HUD.green.setFill(); NSBezierPath(ovalIn: lamp).fill() }
        }) { app.bringToFront() }
    }

    /// Plan gauges and side readouts:
    ///   5H ▮▮▮▮▯▯▯▯▯▯  42% │ RST 2:14
    ///   WK ▮▮▯▯▯▯▯▯▯▯  18% │ TDY 2.7M
    private func gaugeKey() -> HUDKey {
        let u = usage
        let msg = syncMessage
        let worst = max(u.fiveHour ?? 0, u.weekly ?? 0)
        let k = HUDKey(width: 204) { [weak self] r, _ in
            let lit = self?.blinkOn ?? true
            let rowY: [CGFloat] = [4, 16]
            let rows: [(String, Double?)] = [("5H", u.fiveHour), ("WK", u.weekly)]
            if msg != nil || (u.fiveHour == nil && u.weekly == nil) {
                // "headline: detail" messages take two lines; others get a dim caption above.
                let parts = (msg ?? u.planError ?? "ACQUIRING…").uppercased().components(separatedBy: ": ")
                if parts.count == 2 {
                    HUD.text(parts[0], at: NSPoint(x: 7, y: rowY[0]), size: 9, color: HUD.amber)
                    HUD.text(parts[1], at: NSPoint(x: 7, y: rowY[1]), size: 9, color: HUD.amber)
                } else {
                    HUD.text("PLAN USAGE", at: NSPoint(x: 7, y: rowY[0]), size: 8, color: HUD.dim)
                    HUD.text(parts[0], at: NSPoint(x: 7, y: rowY[1] - 1), size: 9, color: HUD.amber)
                }
            } else {
                for (i, (name, pct)) in rows.enumerated() {
                    let c = HUD.level(pct)
                    HUD.text(name, at: NSPoint(x: 7, y: rowY[i]), size: 9, color: HUD.dim)
                    if (pct ?? 0) < 90 || lit {
                        HUD.gauge(pct, in: NSRect(x: 25, y: rowY[i] + 2.5, width: 70, height: 6), color: c)
                    }
                    let v = pct.map { "\(u.stale ? "~" : "")\(Int($0.rounded()))%" } ?? "--%"
                    HUD.text(v, at: NSPoint(x: 133 - HUD.width(v, size: 9), y: rowY[i]), size: 9, color: c)
                }
            }
            // hairline between gauges and readouts
            HUD.dim.withAlphaComponent(0.3).setFill()
            NSRect(x: 139, y: 6, width: 1, height: r.height - 12).fill()

            var rst = "--:--"
            var topLabel = "RST"
            if u.stale, let at = u.asOf {
                topLabel = "AGE"
                rst = ageText(at)
            } else if let reset = u.fiveHourReset, reset > Date() {
                let m = Int(reset.timeIntervalSinceNow / 60)
                rst = String(format: "%d:%02d", m / 60, m % 60)
            }
            HUD.text(topLabel, at: NSPoint(x: 145, y: rowY[0]), size: 9, color: u.stale ? HUD.amber : HUD.dim)
            HUD.text(rst, at: NSPoint(x: 197 - HUD.width(rst, size: 9), y: rowY[0]), size: 9)
            let tdy = compact(u.todayTokens)
            HUD.text("CODE", at: NSPoint(x: 145, y: rowY[1]), size: 9, color: HUD.dim)
            HUD.text(tdy, at: NSPoint(x: 197 - HUD.width(tdy, size: 9), y: rowY[1]), size: 9)
        }
        k.frameColor = HUD.level(worst)
        return wire(k) { [weak self] in self?.syncClaudeUsage() }
    }

    /// ChatGPT/Codex plan limits from Codex's own logs. Numbers are as of the last time Codex ran.
    private func gptGaugeKey() -> HUDKey {
        let g = usage.gpt
        let stale = g.map { Date().timeIntervalSince($0.asOf) > 30 * 60 } ?? false
        let k = HUDKey(width: 146) { r, _ in
            let rowY: [CGFloat] = [4, 16]
            guard let g = g else {
                HUD.text("CODEX USAGE", at: NSPoint(x: 7, y: rowY[0]), size: 8, color: HUD.dim)
                HUD.text("NO DATA YET", at: NSPoint(x: 7, y: rowY[1] - 1), size: 9, color: HUD.amber)
                return
            }
            for (i, w) in g.windows.prefix(2).enumerated() {
                let c = HUD.level(w.pct)
                HUD.text(w.label, at: NSPoint(x: 7, y: rowY[i]), size: 9, color: HUD.dim)
                HUD.gauge(w.pct, in: NSRect(x: 33, y: rowY[i] + 2.5, width: 66, height: 6), color: c)
                let v = "\(stale ? "~" : "")\(Int(w.pct.rounded()))%"
                HUD.text(v, at: NSPoint(x: 138 - HUD.width(v, size: 9), y: rowY[i]), size: 9, color: c)
            }
            if g.windows.count == 1 {
                let plan = (g.plan ?? "PLAN").uppercased()
                HUD.text(plan, at: NSPoint(x: 7, y: rowY[1]), size: 9, color: HUD.dim)
                if stale { HUD.text("AGE " + ageText(g.asOf), at: NSPoint(x: 62, y: rowY[1]), size: 9, color: HUD.amber) }
                else if let rs = g.windows[0].resets {
                    HUD.text("RST " + resetText(rs), at: NSPoint(x: 62, y: rowY[1]), size: 9, color: HUD.dim)
                }
            }
        }
        k.frameColor = HUD.level(g?.windows.map { $0.pct }.max())
        return wire(k) { [weak self] in self?.refreshUsage() }
    }

    /// Two-line data field: small dim caption over a value, optional ▾.
    private func fieldKey(_ caption: String, _ value: String, color: NSColor = HUD.green,
                          chevron: Bool = false, minWidth: CGFloat = 74,
                          action: @escaping () -> Void) -> HUDKey {
        let vw = HUD.width(value, size: 11)
        let w = max(minWidth, max(vw + (chevron ? 13 : 0), HUD.width(caption, size: 7)) + 18)
        let k = HUDKey(width: w) { r, _ in
            HUD.text(caption, at: NSPoint(x: 9, y: 3), size: 7, color: HUD.dim, glow: false)
            HUD.text(value, at: NSPoint(x: 9, y: 12), size: 11, color: color)
            if chevron {
                let x = 9 + vw + 5
                let tri = NSBezierPath()
                tri.move(to: NSPoint(x: x, y: 17.5)); tri.line(to: NSPoint(x: x + 6, y: 17.5)); tri.line(to: NSPoint(x: x + 3, y: 21.5))
                tri.close()
                color.setFill(); tri.fill()
            }
        }
        k.frameColor = color
        return wire(k, action)
    }

    /// "+" with a small NEW caption.
    private func newKey(action: @escaping () -> Void) -> HUDKey {
        wire(HUDKey(width: 38) { r, _ in
            let c = NSPoint(x: r.midX, y: 11.5)
            let p = NSBezierPath()
            p.lineWidth = 1.8
            p.lineCapStyle = .round
            p.move(to: NSPoint(x: c.x - 5, y: c.y)); p.line(to: NSPoint(x: c.x + 5, y: c.y))
            p.move(to: NSPoint(x: c.x, y: c.y - 5)); p.line(to: NSPoint(x: c.x, y: c.y + 5))
            HUD.glow(HUD.green) { HUD.green.setStroke(); p.stroke() }
            HUD.text("NEW", at: NSPoint(x: r.midX - HUD.width("NEW", size: 7) / 2, y: 19), size: 7, color: HUD.dim, glow: false)
        }, action)
    }

    private func labelKey(_ s: String, color: NSColor = HUD.green, action: @escaping () -> Void) -> HUDKey {
        let w = HUD.width(s, size: 11) + 16
        let k = HUDKey(width: max(36, w)) { r, _ in
            HUD.text(s, at: NSPoint(x: (r.width - HUD.width(s, size: 11)) / 2, y: r.midY - 7.5), size: 11, color: color)
        }
        k.frameColor = color
        return wire(k, action)
    }

    /// MFD option: the active one is drawn inverse (green box, black text).
    private func optionKey(_ s: String, selected: Bool, action: @escaping () -> Void) -> HUDKey {
        let w = HUD.width(s, size: 11) + 18
        let k = HUDKey(width: max(44, w)) { r, _ in
            if selected { HUD.green.setFill(); r.insetBy(dx: 3, dy: 4).fill() }
            HUD.text(s, at: NSPoint(x: (r.width - HUD.width(s, size: 11)) / 2, y: r.midY - 7.5), size: 11,
                     color: selected ? HUD.black : HUD.green, glow: !selected)
        }
        return wire(k, action)
    }

    /// The app's mark as a static legend in the model picker.
    private func markTag(_ app: AIApp) -> NSView {
        let k = HUDKey(width: 34) { r, _ in
            let c = NSPoint(x: r.midX, y: r.midY)
            if app == .claude { HUD.claudeMark(at: c, radius: 8, color: HUD.dim) }
            else { HUD.gptMark(at: c, radius: 8, color: HUD.dim) }
        }
        k.framed = false
        k.isEnabled = false
        return k
    }

    /// Small static legend, no frame.
    private func tag(_ s: String) -> NSView {
        let k = HUDKey(width: HUD.width(s, size: 9) + 6) { r, _ in
            HUD.text(s, at: NSPoint(x: 3, y: r.midY - 6), size: 9, color: HUD.dim)
        }
        k.framed = false
        k.isEnabled = false
        return k
    }

    /// Dashed vertical divider with tick marks.
    private func divider() -> NSView {
        let k = HUDKey(width: 9) { r, _ in
            let p = NSBezierPath()
            p.move(to: NSPoint(x: r.midX, y: 2)); p.line(to: NSPoint(x: r.midX, y: r.maxY - 2))
            p.lineWidth = 1
            p.setLineDash([2, 2], count: 2, phase: 0)
            HUD.dim.setStroke(); p.stroke()
            HUD.dim.setFill()
            NSRect(x: r.midX - 3, y: r.midY - 0.5, width: 6, height: 1).fill()
        }
        k.framed = false
        k.isEnabled = false
        return k
    }

    /// Tap the Claude gauge: read the numbers off Claude's Usage screen.
    private func syncClaudeUsage() {
        guard !syncing else { return }
        syncing = true
        syncMessage = "syncing: claude usage"
        rebuild()
        ClaudeUsageScreen.sync { [weak self] reading, err in
            guard let self = self else { return }
            self.syncing = false
            if reading != nil {
                self.syncMessage = nil
                self.usage.planError = nil
                self.refreshUsage()                  // picks up the file we just saved
            } else {
                self.syncMessage = "sync failed: \(err ?? "error")"
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                    self?.syncMessage = nil; self?.rebuild()
                }
            }
            self.rebuild()
        }
    }

    private func choose(_ model: String, for app: AIApp) {
        pickerFor = nil
        status[app] = ("SLEW…", HUD.amber)
        rebuild()
        ModelSwitcher.select(model, in: app) { [weak self] ok, err in
            guard let self = self else { return }
            if ok { Settings.setLastModel(app, model) }
            self.status[app] = ok ? ("LOCK \(model.uppercased())", HUD.green)
                                  : ("FAIL: \((err ?? "error").uppercased())", HUD.red)
            self.rebuild()
            DispatchQueue.main.asyncAfter(deadline: .now() + (ok ? 1.5 : 4)) {
                self.status[app] = nil; self.rebuild()
            }
        }
    }
}

private extension Double {
    func nonZero(or d: Double) -> Double { self > 0 ? self : d }
}

private extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}
