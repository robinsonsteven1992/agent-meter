import AppKit
import SwiftUI

// MARK: - Model
// Every agent, built in or added later, reduces to this shape.

struct Window: Codable {
    var label: String
    var usedPercent: Double
    var resetsAt: Double?      // unix seconds
    var resetsText: String?    // used when no timestamp is known
}

struct Agent: Codable {
    var name: String
    var short: String?         // menu bar abbreviation
    var windows: [Window] = []
    var resetsAvailable: Int?
    var note: String?
    var updated: Double?
    var missing: Bool?         // not installed on this Mac
    var expired: Bool?         // the last reading is from a limit period that has ended
}

let home = FileManager.default.homeDirectoryForCurrentUser.path
let supportDir = home + "/Library/Application Support/AgentMeter"
let providerDir = supportDir + "/providers"

// MARK: - Running tools

func run(_ path: String, _ args: [String], input: String? = nil,
         timeout: Double = 30, until: ((Data) -> Bool)? = nil) -> Data? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: supportDir)
    let out = Pipe(), inp = Pipe()
    p.standardOutput = out
    p.standardInput = inp
    p.standardError = FileHandle.nullDevice
    var data = Data()
    let lock = NSLock()
    let done = DispatchSemaphore(value: 0)
    out.fileHandleForReading.readabilityHandler = { h in
        let chunk = h.availableData
        lock.lock(); data.append(chunk); let snapshot = data; lock.unlock()
        if chunk.isEmpty { h.readabilityHandler = nil; done.signal() }
        else if until?(snapshot) == true { done.signal() }
    }
    // Apps opened from Finder get a bare PATH; npm-installed CLIs need node on it.
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = [URL(fileURLWithPath: path).deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                   env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
    env["USER"] = env["USER"] ?? NSUserName()   // Claude Code needs it to find its sign-in
    p.environment = env
    do { try p.run() } catch { return nil }
    if let s = input { try? inp.fileHandleForWriting.write(contentsOf: Data(s.utf8)) }
    if until == nil { try? inp.fileHandleForWriting.close() }
    let result = done.wait(timeout: .now() + timeout)
    out.fileHandleForReading.readabilityHandler = nil
    if until != nil || result == .timedOut { p.terminate() }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
    lock.lock(); defer { lock.unlock() }
    return result == .success ? data : nil
}

func firstExecutable(_ paths: [String]) -> String? {
    paths.first { FileManager.default.isExecutableFile(atPath: $0) }
}

// MARK: - Claude (local /usage command: no model call)

func parseResetDate(_ text: String) -> Double? {
    var s = text
    var zone = TimeZone.current
    if let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")"), open < close {
        zone = TimeZone(identifier: String(s[s.index(after: open)..<close])) ?? zone
        s = String(s[..<open])
    }
    s = s.trimmingCharacters(in: .whitespaces)
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = zone
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = zone
    let now = Date()
    for format in ["MMM d 'at' h:mma", "MMM d 'at' ha", "h:mma", "ha"] {
        f.dateFormat = format
        guard let d = f.date(from: s) else { continue }
        let dated = format.hasPrefix("MMM")
        var c = cal.dateComponents(dated ? [.month, .day, .hour, .minute] : [.hour, .minute], from: d)
        let today = cal.dateComponents([.year, .month, .day], from: now)
        c.year = today.year
        if !dated { c.month = today.month; c.day = today.day }
        guard var result = cal.date(from: c) else { continue }
        // Undated times roll to tomorrow; dated ones to next year only when far in the past (December to January).
        if result < now.addingTimeInterval(dated ? -180 * 86400 : -3600) {
            result = cal.date(byAdding: dated ? .year : .day, value: 1, to: result)!
        }
        return result.timeIntervalSince1970
    }
    return nil
}

func fetchClaude() -> Agent {
    var a = Agent(name: "Claude", short: "C")
    guard let bin = firstExecutable([home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]) else {
        a.note = "Claude Code not found"; a.missing = true; return a
    }
    guard let data = run(bin, ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                               "--strict-mcp-config", "--setting-sources", ""], timeout: 45),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let text = json["result"] as? String else {
        a.note = "Couldn't read usage. Is Claude Code signed in?"; return a
    }
    let re = try! NSRegularExpression(pattern: #"^Current (session|week)(?: \(([^)]*)\))?: (\d+(?:\.\d+)?)% used(?:.*?resets (.+))?$"#,
                                      options: .anchorsMatchLines)
    let ns = text as NSString
    for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        func group(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
        var label = "5-hour"
        if group(1) == "week" {
            let scope = group(2) ?? "all models"
            label = scope == "all models" ? "Weekly" : "Weekly · \(scope)"
        }
        let resets = group(4)
        a.windows.append(Window(label: label, usedPercent: Double(group(3)!) ?? 0,
                                resetsAt: resets.flatMap(parseResetDate), resetsText: resets))
    }
    if a.windows.isEmpty { a.note = "No limits reported by /usage" }
    return a
}

// MARK: - ChatGPT / Codex (account query on the local app server: no model call)

func fetchCodex() -> Agent {
    var a = Agent(name: "ChatGPT / Codex", short: "GPT")
    guard let bin = firstExecutable(["/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
                                     "/opt/homebrew/bin/codex", "/usr/local/bin/codex", home + "/.local/bin/codex"]) else {
        a.note = "Codex not found"; a.missing = true; return a
    }
    let requests = """
    {"id":1,"method":"initialize","params":{"clientInfo":{"name":"agent-meter","version":"1.0"}}}
    {"method":"initialized"}
    {"id":2,"method":"account/rateLimits/read"}

    """
    func reply(_ d: Data) -> [String: Any]? {
        for line in d.split(separator: 10) {
            if let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], o["id"] as? Int == 2 { return o }
        }
        return nil
    }
    guard let data = run(bin, ["app-server"], input: requests, until: { reply($0) != nil }),
          let result = reply(data)?["result"] as? [String: Any],
          let limits = result["rateLimits"] as? [String: Any] else {
        a.note = "Couldn't read usage. Is ChatGPT/Codex signed in?"; return a
    }
    for key in ["primary", "secondary"] {
        guard let w = limits[key] as? [String: Any], let used = w["usedPercent"] as? Double else { continue }
        let mins = w["windowDurationMins"] as? Int ?? 0
        let label = mins == 300 ? "5-hour" : mins == 10080 ? "Weekly" : mins >= 1440 ? "\(mins / 1440)-day" : "\(mins / 60)-hour"
        a.windows.append(Window(label: label, usedPercent: used, resetsAt: w["resetsAt"] as? Double))
    }
    a.resetsAvailable = (result["rateLimitResetCredits"] as? [String: Any])?["availableCount"] as? Int
    return a
}

// MARK: - Grok (the reading Grok Bot saves on disk: no sign-in, no network)

func fetchGrok() -> Agent {
    var a = Agent(name: "Grok", short: "Grok")
    let dir = home + "/Library/Application Support/Grok Bot/sand-client-persistence"
    var newest: (readAt: Double, usage: [String: Any])?
    for file in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".kblob") {
        guard let data = FileManager.default.contents(atPath: dir + "/" + file),
              data.range(of: Data("\"percentUsed\"".utf8)) != nil,
              let start = data.firstIndex(of: UInt8(ascii: "{")),   // a quoted key precedes the JSON
              let json = try? JSONSerialization.jsonObject(with: data[start...]) as? [String: Any],
              let value = json["value"] as? [String: Any],
              let reading = value["reading"] as? [String: Any],
              let usage = reading["usage"] as? [String: Any], usage["percentUsed"] is Double else { continue }
        let readAt = (reading["readAtMs"] as? Double ?? 0) / 1000
        if readAt > (newest?.readAt ?? -1) { newest = (readAt, usage) }
    }
    guard let found = newest, let used = found.usage["percentUsed"] as? Double else {
        a.note = "No saved reading. Open Grok Bot once."
        a.missing = !FileManager.default.fileExists(atPath: home + "/Library/Application Support/Grok Bot")
        return a
    }
    let reset = (found.usage["nextResetMs"] as? Double).map { $0 / 1000 }
    let when = Date(timeIntervalSince1970: found.readAt).formatted(date: .abbreviated, time: .shortened)
    if let r = reset, r < Date().timeIntervalSince1970 {
        a.note = "Week reset since the last reading (\(when)). Open Grok Bot to update."
        a.expired = true
        return a
    }
    a.updated = found.readAt
    a.windows = [Window(label: "Weekly", usedPercent: used, resetsAt: reset)]
    a.note = "As of \(when), from Grok Bot. Open it to update."
    return a
}

// MARK: - Added agents: any executable in providers/ that prints one Agent as JSON

func fetchCustom() -> [Agent] {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: providerDir)) ?? []
    return files.sorted().compactMap { file in
        let path = providerDir + "/" + file
        var isDir: ObjCBool = false
        guard !file.hasPrefix("."), FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        guard let data = run(path, []), let agent = try? JSONDecoder().decode(Agent.self, from: data) else {
            return Agent(name: file, note: "Provider script failed or printed invalid JSON")
        }
        return agent
    }
}

let builtInAgents: [(name: String, fetch: () -> Agent)] = [("Claude", fetchClaude), ("ChatGPT / Codex", fetchCodex), ("Grok", fetchGrok)]

func fetchAll(skip: Set<String> = []) -> [Agent] {
    try? FileManager.default.createDirectory(atPath: providerDir, withIntermediateDirectories: true)
    let builtIn = builtInAgents.filter { !skip.contains($0.name) }   // hidden agents cost nothing
    var results = [Agent?](repeating: nil, count: builtIn.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: builtIn.count) { i in
        let r = builtIn[i].fetch()
        lock.lock(); results[i] = r; lock.unlock()
    }
    let now = Date().timeIntervalSince1970
    return (results.compactMap { $0 } + fetchCustom()).map { var a = $0; a.updated = a.updated ?? now; return a }
}

// MARK: - Views

final class Store: ObservableObject {
    @Published var agents: [Agent] = []
    @Published var loading = false
    @Published var updated: Date?
    @Published var names = builtInAgents.map(\.name)
    var onChange: () -> Void = {}
    private var again = false

    // Grok is just a local file, so it can be re-read often at almost no cost.
    func rereadGrok() {
        guard !loading, let i = agents.firstIndex(where: { $0.name == "Grok" }) else { return }
        agents[i] = fetchGrok()
        onChange()
    }

    func refresh() {
        if loading { again = true; return }   // run once more, so a changed setting is not missed
        let hidden = Prefs.shared.hidden
        loading = true
        DispatchQueue.global(qos: .utility).async {
            let fresh = fetchAll(skip: hidden)
            DispatchQueue.main.async {
                // A failed read keeps the last good numbers, marked as old.
                self.agents = fresh.map { new in
                    guard new.windows.isEmpty, new.expired != true, new.missing != true,
                          var old = self.agents.first(where: { $0.name == new.name && !$0.windows.isEmpty }) else { return new }
                    let time = Date(timeIntervalSince1970: old.updated ?? 0).formatted(date: .omitted, time: .shortened)
                    old.note = "Refresh failed, showing \(time) numbers"
                    return old
                }
                for a in fresh where !self.names.contains(a.name) { self.names.append(a.name) }
                self.updated = Date()
                self.loading = false
                self.onChange()
                if self.again { self.again = false; self.refresh() }
            }
        }
    }
}

func color(_ percent: Double) -> Color { percent >= 85 ? .red : percent >= 60 ? .orange : .green }

func resetLine(_ w: Window, now: Date) -> String {
    guard let t = w.resetsAt else { return w.resetsText.map { "resets \($0)" } ?? "" }
    let date = Date(timeIntervalSince1970: t)
    let left = Int(date.timeIntervalSince(now))
    if left <= 0 { return "reset due" }
    let d = left / 86400, h = left % 86400 / 3600, m = left % 3600 / 60
    let span = d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    let f = DateFormatter()
    f.dateFormat = left < 86400 ? "h:mm a" : "EEE h:mm a"
    return "resets in \(span) · \(f.string(from: date))"
}

struct AgentView: View {
    let agent: Agent
    let now: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(agent.name).font(.headline)
                Spacer()
                if let n = agent.resetsAvailable {
                    Text("\(n) reset\(n == 1 ? "" : "s") available")
                        .font(.caption).foregroundStyle(n > 0 ? Color.blue : Color.secondary)
                }
            }
            ForEach(Array(agent.windows.enumerated()), id: \.offset) { _, w in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(w.label).font(.caption)
                        Spacer()
                        Text("\(Int(w.usedPercent.rounded()))% used · \(max(0, 100 - Int(w.usedPercent.rounded())))% left")
                            .font(.caption.monospacedDigit())
                    }
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.12))
                            Capsule().fill(color(w.usedPercent))
                                .frame(width: g.size.width * min(max(w.usedPercent, 0), 100) / 100)
                        }
                    }.frame(height: 6)
                    Text(resetLine(w, now: now)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let note = agent.note { Text(note).font(.caption2).foregroundStyle(.secondary) }
            if agent.name == "Grok", let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anysphere.sand") {
                Button("Open Grok Bot") { NSWorkspace.shared.openApplication(at: app, configuration: .init()) }
                    .controlSize(.small)
            }
        }
    }
}

struct PanelView: View {
    @ObservedObject var store: Store
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var page: Page
    var body: some View {
        Group {
            if page.settings { SettingsView(prefs: prefs, store: store, page: page) } else { usage }
        }
        .padding(14)
        .frame(width: 320)
    }

    var usage: some View {
        let shown = store.agents.filter(prefs.shows)
        return VStack(alignment: .leading, spacing: 12) {
            if shown.isEmpty {
                Text(store.updated == nil ? "Reading usage…" : "No agents to show. Turn some on in Settings.").foregroundStyle(.secondary)
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, a in
                AgentView(agent: a, now: Date())
                Divider()
            }
            HStack {
                Text(store.loading ? "Refreshing…" : store.updated.map { "Updated \($0.formatted(date: .omitted, time: .shortened))" } ?? "")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Refresh") { store.refresh() }
                Button("Settings") { page.openSettings() }
                Button("Quit") { NSApp.terminate(nil) }
            }.controlSize(.small)
        }
    }
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let page = Page()
    let prefs = Prefs.shared
    lazy var alerts = Alerts(prefs)
    var refreshTimer: Timer?
    var item: NSStatusItem!
    let popover = NSPopover()
    var clickMonitor: Any?

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let button = item.button!
        button.title = "◔ …"
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        button.target = self
        button.action = #selector(clicked)
        let host = NSHostingController(rootView: PanelView(store: store, page: page))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .applicationDefined
        popover.animates = false
        store.onChange = { [weak self] in
            guard let self else { return }
            self.updateTitle()
            self.alerts.check(self.store.agents)
        }
        prefs.onChange = { [weak self] in self?.updateTitle(); self?.scheduleRefresh() }
        store.refresh()
        scheduleRefresh()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.store.rereadGrok() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self?.store.refresh() }   // give the network a moment
        }
    }

    func scheduleRefresh() {
        let seconds = Double(prefs.refreshMinutes * 60)
        if refreshTimer?.timeInterval == seconds { return }
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in self?.store.refresh() }
    }

    func updateTitle() { item.button?.title = barTitle(store.agents, prefs) }

    @objc func clicked() { popover.isShown ? close() : show() }

    func show() {
        guard let button = item.button else { return }
        page.settings = false
        store.rereadGrok()
        store.objectWillChange.send()   // redraw countdowns
        if let u = store.updated, Date().timeIntervalSince(u) > 60 { store.refresh() }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // A click anywhere else closes the panel; clicks on the icon are left to clicked().
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if self?.item.button?.window?.frame.contains(NSEvent.mouseLocation) != true { self?.close() }
        }
    }

    func close() {
        popover.close()
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }
}

// MARK: - Entry
// --print dumps the readings; --snapshot <file> renders the panel to a PNG (add --settings for that page).

signal(SIGPIPE, SIG_IGN)   // writing to a tool that already quit returns an error instead of crashing
let args = CommandLine.arguments
if args.contains("--print") {
    let enc = JSONEncoder()
    enc.outputFormatting = .prettyPrinted
    print(String(data: try! enc.encode(fetchAll()), encoding: .utf8)!)
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 {
    MainActor.assumeIsolated {
        let store = Store()
        store.agents = fetchAll()
        store.updated = Date()
        let page = Page()
        if args.contains("--settings") { page.openSettings() }
        let view = NSHostingView(rootView: PanelView(store: store, page: page).background(Color(nsColor: .windowBackgroundColor)))
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        let win = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 1]))
    }
    exit(0)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
