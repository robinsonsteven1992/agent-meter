import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Saved settings

final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d: UserDefaults
    var onChange: () -> Void = {}

    enum BarMode: String, CaseIterable { case all = "All agents", closest = "Closest to its limit", icon = "Icon only" }
    enum BarWindows: String, CaseIterable { case both = "5-hour and weekly", short = "5-hour only", week = "Weekly only" }

    @Published var barMode: BarMode { didSet { save(barMode.rawValue, "barMode") } }
    @Published var barWindows: BarWindows { didSet { save(barWindows.rawValue, "barWindows") } }
    @Published var refreshMinutes: Int { didSet { save(refreshMinutes, "refreshMinutes") } }
    @Published var hidden: Set<String> { didSet { save(hidden.sorted(), "hidden") } }
    @Published var hideMissing: Bool { didSet { save(hideMissing, "hideMissing") } }
    @Published var alertNear: Bool { didSet { save(alertNear, "alertNear") } }
    @Published var alertPercent: Int { didSet { save(alertPercent, "alertPercent") } }
    @Published var alertReset: Bool { didSet { save(alertReset, "alertReset") } }

    init(_ defaults: UserDefaults = .standard) {
        d = defaults
        d.register(defaults: ["refreshMinutes": 5, "hideMissing": true, "alertPercent": 80])
        barMode = BarMode(rawValue: d.string(forKey: "barMode") ?? "") ?? .all
        barWindows = BarWindows(rawValue: d.string(forKey: "barWindows") ?? "") ?? .both
        refreshMinutes = max(1, d.integer(forKey: "refreshMinutes"))
        hidden = Set(d.stringArray(forKey: "hidden") ?? [])
        hideMissing = d.bool(forKey: "hideMissing")
        alertNear = d.bool(forKey: "alertNear")
        alertPercent = d.integer(forKey: "alertPercent")
        alertReset = d.bool(forKey: "alertReset")
    }

    private func save(_ value: Any, _ key: String) { d.set(value, forKey: key); onChange() }

    func shows(_ a: Agent) -> Bool { !hidden.contains(a.name) && !(hideMissing && a.missing == true) }

    // Limits already alerted on, with the percentage used, so a relaunch doesn't repeat them.
    var alerted: [String: Int] {
        get { d.dictionary(forKey: "alerted") as? [String: Int] ?? [:] }
        set { d.set(newValue, forKey: "alerted") }
    }
}

// MARK: - Menu bar text

func barTitle(_ agents: [Agent], _ prefs: Prefs, now: Double = Date().timeIntervalSince1970) -> String {
    let shown = agents.filter(prefs.shows)
    if prefs.barMode == .icon || (shown.isEmpty && !agents.isEmpty) { return "◔" }
    var list = shown.filter { !$0.windows.isEmpty || $0.expired == true }
    if prefs.barMode == .closest {
        func peak(_ a: Agent) -> Double { a.windows.map(\.usedPercent).max() ?? -1 }
        list = list.max { peak($0) < peak($1) }.map { [$0] } ?? []
    }
    let parts = list.map { a -> String in
        let name = a.short ?? String(a.name.prefix(1))
        if a.windows.isEmpty { return "\(name) ?" }
        let main = a.windows.filter { $0.label == "5-hour" || $0.label == "Weekly" }
        let base = main.isEmpty ? Array(a.windows.prefix(2)) : main
        let wanted = base.filter { prefs.barWindows == .both || $0.label == (prefs.barWindows == .short ? "5-hour" : "Weekly") }
        let old = now - (a.updated ?? 0) > 3600
        return "\(name) \(old ? "~" : "")" + (wanted.isEmpty ? base : wanted).map { "\(Int($0.usedPercent.rounded()))" }.joined(separator: "·")
    }
    return parts.isEmpty ? "◔ !" : "◔ " + parts.joined(separator: "  ")
}

// MARK: - Alerts

final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    private var last: [String: Window] = [:]
    private let prefs: Prefs
    var send: (String, String) -> Void = Alerts.notify

    init(_ prefs: Prefs) {
        self.prefs = prefs
        super.init()
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    }

    func check(_ agents: [Agent], now: Double = Date().timeIntervalSince1970) {
        var alerted = prefs.alerted
        for a in agents where prefs.shows(a) {
            if a.expired == true {   // the week ended, but there is no new reading yet
                for key in last.keys where key.hasPrefix(a.name + "|") {
                    if prefs.alertReset { send("\(a.name) limit reset", "Your \(last[key]!.label.lowercased()) limit has reset.") }
                    last[key] = nil
                    alerted[key] = nil
                }
            }
            for w in a.windows {
                let key = a.name + "|" + w.label
                if let old = last[key], w.usedPercent < old.usedPercent {
                    let ended = old.resetsAt.map { $0 <= now + 60 } ?? false
                    let moved = (w.resetsAt ?? 0) > (old.resetsAt ?? .infinity) + 1800
                    if ended || moved {
                        alerted[key] = nil
                        if prefs.alertReset { send("\(a.name) limit reset", "Your \(w.label.lowercased()) limit has reset. \(Int(w.usedPercent.rounded()))% used.") }
                    }
                }
                last[key] = w
                if w.usedPercent < Double(prefs.alertPercent) - 5 { alerted[key] = nil }
                if prefs.alertNear, w.usedPercent >= Double(prefs.alertPercent), alerted[key] != prefs.alertPercent {
                    alerted[key] = prefs.alertPercent
                    send("\(a.name) is at \(Int(w.usedPercent.rounded()))%", ["\(w.label) limit", resetLine(w, now: Date(timeIntervalSince1970: now))].filter { !$0.isEmpty }.joined(separator: ", ") + ".")
                }
            }
        }
        if alerted != prefs.alerted { prefs.alerted = alerted }
    }

    static func notify(_ title: String, _ body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    // Asks macOS for permission (it prompts once), then reports whether alerts can appear.
    static func authorize(_ done: @escaping (Bool) -> Void) {
        guard Bundle.main.bundleIdentifier != nil else { return done(false) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .sound]) }
}

// MARK: - Settings page

// Held in an object because the SwiftUI @State macro needs full Xcode to build.
final class Page: ObservableObject {
    @Published var settings = false
    @Published var login = false
    @Published var loginNote: String?
    @Published var alertNote: String?

    func openSettings() {
        login = SMAppService.mainApp.status == .enabled   // may have changed in System Settings
        loginNote = nil
        alertNote = nil
        settings = true
    }
}

struct SettingsView: View {
    @ObservedObject var prefs: Prefs
    @ObservedObject var store: Store
    @ObservedObject var page: Page

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { page.settings = false } label: { Label("Back", systemImage: "chevron.left") }.controlSize(.small)
                Spacer()
                Text("Settings").font(.headline)
            }
            Divider()
            section("General")
            row("Start at login", Binding(get: { page.login }, set: setLogin))
            if let n = page.loginNote { hint(n) }
            menu("Refresh every", $prefs.refreshMinutes, [1, 5, 15, 30]) { "\($0) min" }
            Divider()
            section("Menu bar")
            menu("Show", $prefs.barMode, Prefs.BarMode.allCases) { $0.rawValue }
            menu("Numbers", $prefs.barWindows, Prefs.BarWindows.allCases) { $0.rawValue }
                .disabled(prefs.barMode == .icon)
            Divider()
            section("Alerts")
            row("When close to a limit", alertBinding(\.alertNear))
            menu("Alert at", $prefs.alertPercent, [50, 70, 80, 90, 95]) { "\($0)% used" }
                .disabled(!prefs.alertNear)
            row("When a limit resets", alertBinding(\.alertReset))
            if let n = page.alertNote { hint(n) }
            if prefs.alertNear || prefs.alertReset {
                Button("Send a test alert") {
                    askThen { Alerts.notify("AgentMeter", "Alerts are working.") }
                }.controlSize(.small)
            }
            Divider()
            section("Agents")
            ForEach(store.names, id: \.self) { name in
                row(name, Binding(get: { !prefs.hidden.contains(name) },
                                  set: { on in if on { prefs.hidden.remove(name); store.refresh() } else { prefs.hidden.insert(name) } }))
            }
            row("Hide agents that aren't installed", $prefs.hideMissing)
            Button("Add an agent…") { NSWorkspace.shared.open(URL(fileURLWithPath: providerDir)) }.controlSize(.small)
        }
        .font(.callout)
    }

    private func section(_ t: String) -> some View { Text(t).font(.caption.bold()).foregroundStyle(.secondary) }
    private func hint(_ t: String) -> some View {
        Text(t).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func row(_ t: String, _ on: Binding<Bool>) -> some View {
        HStack { Text(t); Spacer(); Toggle(t, isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.mini) }
    }

    private func menu<T: Hashable>(_ t: String, _ value: Binding<T>, _ options: [T], _ name: @escaping (T) -> String) -> some View {
        HStack {
            Text(t)
            Spacer()
            Picker(t, selection: value) { ForEach(options, id: \.self) { Text(name($0)).tag($0) } }.labelsHidden().fixedSize()
        }
    }

    private func setLogin(_ on: Bool) {
        page.loginNote = nil
        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
        catch { page.loginNote = "macOS refused: \(error.localizedDescription)" }
        let status = SMAppService.mainApp.status
        page.login = status == .enabled
        if on && status == .requiresApproval {
            page.loginNote = "Turn AgentMeter on in System Settings → General → Login Items."
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func alertBinding(_ path: ReferenceWritableKeyPath<Prefs, Bool>) -> Binding<Bool> {
        Binding(get: { prefs[keyPath: path] }, set: { on in
            prefs[keyPath: path] = on
            if on { askThen {} } else { page.alertNote = nil }
        })
    }

    private func askThen(_ then: @escaping () -> Void) {
        Alerts.authorize { ok in
            page.alertNote = ok ? nil : "Notifications are blocked. Allow AgentMeter in System Settings → Notifications."
            if ok { then() }
        }
    }
}
