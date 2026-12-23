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
    if p.isRunning { p.terminate() }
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
        if result < now.addingTimeInterval(-3600) {
            result = cal.date(byAdding: dated ? .year : .day, value: 1, to: result)!
        }
        return result.timeIntervalSince1970
    }
    return nil
}

func fetchClaude() -> Agent {
    var a = Agent(name: "Claude", short: "C")
    guard let bin = firstExecutable([home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]) else {
        a.note = "Claude Code not found"; return a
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
        a.note = "Codex not found"; return a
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
        let label = mins == 300 ? "5-hour" : mins == 10080 ? "Weekly" : "\(mins / 60)-hour"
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
              let start = data.firstIndex(of: UInt8(ascii: "{")),   // a quoted key precedes the JSON
              let json = try? JSONSerialization.jsonObject(with: data[start...]) as? [String: Any],
              let value = json["value"] as? [String: Any],
              let reading = value["reading"] as? [String: Any],
              let usage = reading["usage"] as? [String: Any], usage["percentUsed"] is Double else { continue }
        let readAt = (reading["readAtMs"] as? Double ?? 0) / 1000
        if readAt > (newest?.readAt ?? -1) { newest = (readAt, usage) }
    }
    guard let found = newest, let used = found.usage["percentUsed"] as? Double else {
        a.note = "No saved reading. Open Grok Bot once."; return a
    }
    let reset = (found.usage["nextResetMs"] as? Double).map { $0 / 1000 }
    let when = Date(timeIntervalSince1970: found.readAt).formatted(date: .abbreviated, time: .shortened)
    if let r = reset, r < Date().timeIntervalSince1970 {
        a.note = "Week reset since the last reading (\(when)). Open Grok Bot to update."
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
        guard !file.hasPrefix("."), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        guard let data = run(path, []), let agent = try? JSONDecoder().decode(Agent.self, from: data) else {
            return Agent(name: file, note: "Provider script failed or printed invalid JSON")
        }
        return agent
    }
}

func fetchAll() -> [Agent] {
    try? FileManager.default.createDirectory(atPath: providerDir, withIntermediateDirectories: true)
    let builtIn: [() -> Agent] = [fetchClaude, fetchCodex, fetchGrok]
    var results = [Agent?](repeating: nil, count: builtIn.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: builtIn.count) { i in
        let r = builtIn[i]()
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
    var onChange: () -> Void = {}

    // Grok is just a local file, so it can be re-read often at almost no cost.
    func rereadGrok() {
        guard !loading, let i = agents.firstIndex(where: { $0.name == "Grok" }) else { return }
        agents[i] = fetchGrok()
        onChange()
    }

    func refresh() {
        if loading { return }
        loading = true
        DispatchQueue.global(qos: .utility).async {
            let fresh = fetchAll()
            DispatchQueue.main.async {
                // A failed read keeps the last good numbers, marked as old.
                self.agents = fresh.map { new in
                    guard new.windows.isEmpty, new.name != "Grok",
                          var old = self.agents.first(where: { $0.name == new.name && !$0.windows.isEmpty }) else { return new }
                    let time = Date(timeIntervalSince1970: old.updated ?? 0).formatted(date: .omitted, time: .shortened)
                    old.note = "Refresh failed, showing \(time) numbers"
                    return old
                }
                self.updated = Date()
                self.loading = false
                self.onChange()
            }
        }
    }
}

func color(_ percent: Double) -> Color { percent >= 85 ? .red : percent >= 60 ? .orange : .green }

func resetLine(_ w: Window) -> String {
    guard let t = w.resetsAt else { return w.resetsText.map { "resets \($0)" } ?? "" }
    let date = Date(timeIntervalSince1970: t)
    let left = Int(date.timeIntervalSinceNow)
    if left <= 0 { return "reset due" }
    let d = left / 86400, h = left % 86400 / 3600, m = left % 3600 / 60
    let span = d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    let f = DateFormatter()
    f.dateFormat = left < 86400 ? "h:mm a" : "EEE h:mm a"
    return "resets in \(span) · \(f.string(from: date))"
}

struct AgentView: View {
    let agent: Agent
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
                    Text(resetLine(w)).font(.caption2).foregroundStyle(.secondary)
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
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.agents.isEmpty { Text("Reading usage…").foregroundStyle(.secondary) }
            ForEach(Array(store.agents.enumerated()), id: \.offset) { _, a in
                AgentView(agent: a)
                Divider()
            }
            HStack {
                Text(store.loading ? "Refreshing…" : store.updated.map { "Updated \($0.formatted(date: .omitted, time: .shortened))" } ?? "")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Refresh") { store.refresh() }
                Button("Add agent") { NSWorkspace.shared.open(URL(fileURLWithPath: providerDir)) }
                Button("Quit") { NSApp.terminate(nil) }
            }.controlSize(.small)
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    var item: NSStatusItem!
    let popover = NSPopover()
    var hoverTimer: Timer?
    var pinned = false
    var outside = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let button = item.button!
        button.title = "◔ …"
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        button.target = self
        button.action = #selector(clicked)
        button.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                              owner: self, userInfo: nil))
        let host = NSHostingController(rootView: PanelView(store: store))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .applicationDefined
        popover.animates = false
        store.onChange = { [weak self] in self?.updateTitle() }
        store.refresh()
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.store.refresh() }
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.store.rereadGrok() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self?.store.refresh() }   // give the network a moment
        }
    }

    func updateTitle() {
        let parts = store.agents.compactMap { a -> String? in
            let name = a.short ?? String(a.name.prefix(1))
            if a.windows.isEmpty { return a.name == "Grok" && a.note?.hasPrefix("Week reset") == true ? "\(name) ?" : nil }
            let main = a.windows.filter { $0.label == "5-hour" || $0.label == "Weekly" }
            let shown = main.isEmpty ? Array(a.windows.prefix(2)) : main
            let old = a.name == "Grok" && Date().timeIntervalSince1970 - (a.updated ?? 0) > 3600
            return "\(name) \(old ? "~" : "")" + shown.map { "\(Int($0.usedPercent.rounded()))" }.joined(separator: "·")
        }
        item.button?.title = parts.isEmpty ? "◔ !" : "◔ " + parts.joined(separator: "  ")
    }

    @objc func mouseEntered(with event: NSEvent) { show() }
    @objc func mouseExited(with event: NSEvent) {}

    @objc func clicked() {
        if popover.isShown && pinned { close() } else { show(); pinned = true }
    }

    func show() {
        store.rereadGrok()
        if let u = store.updated, Date().timeIntervalSince(u) > 60 { store.refresh() }
        guard !popover.isShown, let button = item.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        outside = 0
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.checkHover() }
    }

    // Close once the pointer has left both the icon and the panel (unless clicked open).
    func checkHover() {
        let mouse = NSEvent.mouseLocation
        let icon = item.button?.window?.frame.insetBy(dx: -4, dy: -10) ?? .zero
        let panel = popover.contentViewController?.view.window?.frame.insetBy(dx: -10, dy: -10) ?? .zero
        if icon.contains(mouse) || panel.contains(mouse) { outside = 0; return }
        outside += 1
        let clickedAway = NSEvent.pressedMouseButtons != 0
        if clickedAway || (!pinned && outside >= 2) { close() }
    }

    func close() {
        popover.performClose(nil)
        pinned = false
        hoverTimer?.invalidate()
    }
}

// MARK: - Entry
// --print dumps the readings; --snapshot <file> renders the panel to a PNG.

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
        let view = NSHostingView(rootView: PanelView(store: store).background(Color(nsColor: .windowBackgroundColor)))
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
