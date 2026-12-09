// VPN Hub model: status polling, connect/disconnect, notifications, auto-reconnect,
// history, the shared status file and vpnhub:// links.
import SwiftUI
import AppKit
import UserNotifications

final class Flag: ObservableObject { @Published var value = true }

enum Phase: Equatable {
    case on, off, setup, waiting, connecting, disconnecting, input
    var label: String {
        switch self {
        case .on: "Connected"; case .off: "Not connected"; case .setup: "Setup needed"
        case .waiting: "Awaiting approval"; case .connecting: "Connecting…"
        case .disconnecting: "Disconnecting…"; case .input: "Needs your input"
        }
    }
    var color: Color {
        switch self {
        case .on: UI.good; case .off: .secondary; case .setup, .input: UI.warn
        case .waiting: .yellow; case .connecting, .disconnecting: UI.accent
        }
    }
    var busy: Bool { self == .connecting || self == .disconnecting }
    var key: String { "\(self)" }
}

final class Model: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Model()

    @Published var status: [String: String] = [:]
    @Published var transition: [String: (up: Bool, until: Date)] = [:]
    @Published var focus: String?
    @Published var showSwitcher = false
    @Published var requestedTab: Tab?
    @Published var editing: VPN?
    @Published var showSetup = false
    @Published var adding = false
    @Published var toast: String?
    private(set) var jobs: [String: Job] = [:]
    let live = Live()
    let health = ServerHealth()
    /// Whether a VPN Hub window is on screen (animations pause when not).
    let visibleFlag = Flag()
    /// Opens the main window (set by a view that has `openWindow`).
    var openMain: (() -> Void)?

    private var timer: Timer?
    private var tick = 0
    private var afterExit: [String: () -> Void] = [:]
    private var sessionStart: [String: Date] = [:]
    private var wanted: [String: Bool] = [:]        // what the user last asked for
    private var retries: [String: Int] = [:]
    private var loaded = false

    override init() {
        super.init()
        live.active = { [weak self] in
            guard let self else { return [] }
            return Set(vpns.filter { self.isOn($0.id) }.map(\.id))
        }
        live.kindsFor = { Dictionary(vpns.map { ($0.id, ($0.kind, $0.tunnelIP ?? "")) }, uniquingKeysWith: { a, _ in a }) }
        live.probesFor = { Dictionary(vpns.compactMap { v in v.probe.map { (v.id, $0) } }, uniquingKeysWith: { a, _ in a }) }
        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        nc.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.beat() }
    }

    // MARK: polling (slower when no window is on screen)

    var windowVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.styleMask.contains(.titled) }
    }

    private func beat() {
        tick += 1
        let vis = windowVisible
        live.visible = vis
        if visibleFlag.value != vis { visibleFlag.value = vis; if ProcessInfo.processInfo.environment["VPNHUB_DEBUG"] != nil { FileHandle.standardError.write("visible=\(vis) windows=\(NSApp.windows.map { "\($0.className) v=\($0.isVisible) occ=\($0.occlusionState.contains(.visible)) t=\($0.styleMask.contains(.titled))" })\n".data(using: .utf8)!) } }
        let anyBusy = !transition.isEmpty || jobs.values.contains { $0.running }
        if tick % (vis || anyBusy ? 2 : 8) == 0 { refresh() }
        if vis, tick % 15 == 0, let id = focusID, isOn(id), let v = Store.shared.vpn(id) { health.check(v) }
    }

    /// The VPN shown in the main window (for server checks).
    var focusID: String? { UserDefaults.standard.string(forKey: "selectedVPN") }

    func job(_ id: String) -> Job {
        if let j = jobs[id] { return j }
        let j = Job(id: id)
        j.onPrompt = { [weak self] in
            guard let self else { return }
            self.focus = id
            if !NSApp.isActive {
                NSApp.requestUserAttention(.criticalRequest)
                if Pref.bool(Pref.notifyInput) {
                    let name = Store.shared.vpn(id)?.name ?? id
                    let what = j.prompt?.text.trimmingCharacters(in: CharacterSet(charactersIn: ": ")) ?? "an answer"
                    self.notify("\(name) needs you", what, id: id)
                }
            }
        }
        j.onExit = { [weak self] code in
            guard let self else { return }
            self.refresh()
            if code != 0, self.wanted[id] == true {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard !self.isOn(id) else { return }
                    History.shared.add(HistoryEntry(vpn: id, start: Date(), end: Date(),
                                                    result: j.lastStopped ? .cancelled : .failed,
                                                    note: j.lastStopped ? "" : (j.lastError ?? "exit \(code)")))
                    self.wanted[id] = nil
                }
            }
            if let next = self.afterExit.removeValue(forKey: id) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: next)
            }
        }
        jobs[id] = j
        return j
    }

    /// One status read at a time; a refresh asked for meanwhile runs once the current one ends.
    private var reading = false, readAgain = false

    func refresh() {
        if reading { readAgain = true; return }
        reading = true
        DispatchQueue.global(qos: .utility).async {
            var s: [String: String] = [:]
            let list = DispatchQueue.main.sync { vpns }
            for line in Engine.statusLines(list).split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                if parts.count == 2 { s[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            DispatchQueue.main.async {
                self.apply(s)
                self.reading = false
                if self.readAgain { self.readAgain = false; self.refresh() }
            }
        }
    }

    /// VPNs that read "off" once while we thought they were on; a drop counts only if the next read agrees.
    private var suspectDrop: Set<String> = []

    private func apply(_ raw: [String: String]) {
        guard !raw.isEmpty else { return }
        let old = status
        var s = raw
        if loaded {
            for v in vpns where on(old, v.id) && !on(raw, v.id) && wanted[v.id] != false {
                if suspectDrop.insert(v.id).inserted {
                    s[v.id] = old[v.id]          // keep it "on" until a second read confirms
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
                }
            }
            suspectDrop = suspectDrop.filter { !on(raw, $0) && on(s, $0) }
        }
        if s != status { withAnimation(.snappy) { status = s } }
        if loaded { diff(old, s) } else {
            for v in vpns where isOn(v.id) { sessionStart[v.id] = Date() }
            loaded = true
        }
        let direct = connected.allSatisfy { $0.isSplitTunnel }
        if direct && !live.direct && live.home == nil { live.fetchGeo() }
        live.direct = direct
        let now = Date()
        for (id, t) in transition where now > t.until || isOn(id) == t.up { transition[id] = nil }
        writeStatusFile()
    }

    private func on(_ map: [String: String], _ id: String) -> Bool {
        let x = (map[id] ?? "").lowercased()
        return x.hasPrefix("connected") || (x.hasPrefix("app open") && !x.contains("not connected"))
    }

    /// Connected / dropped / approval events.
    private func diff(_ old: [String: String], _ new: [String: String]) {
        for v in vpns {
            let id = v.id
            let was = on(old, id), now = on(new, id)
            if !was && now {
                sessionStart[id] = Date()
                if wanted[id] != nil || retries[id, default: 0] > 0 {
                    job(id).log(retries[id, default: 0] > 0 ? "Reconnected" : "Connected", .ok)
                }
                wanted[id] = nil
                retries[id] = 0
                if !NSApp.isActive, Pref.bool(Pref.notifyConnect) { notify("Connected to \(v.name)", v.client, id: id) }
            } else if was && !now {
                let start = sessionStart.removeValue(forKey: id) ?? Date()
                if wanted[id] == false {
                    History.shared.add(HistoryEntry(vpn: id, start: start, end: Date(), result: .connected))
                    wanted[id] = nil
                } else {
                    History.shared.add(HistoryEntry(vpn: id, start: start, end: Date(), result: .dropped, note: new[id] ?? ""))
                    job(id).log("Connection dropped", .warn)
                    let tries = retries[id, default: 0]
                    if v.reconnects && !v.isInteractive && tries < 2 {
                        retries[id] = tries + 1
                        job(id).log("Reconnecting (try \(tries + 1) of 2)…", .info)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if !self.isOn(id) { self.connect(v, auto: true) } }
                        if Pref.bool(Pref.notifyDrop) { notify("\(v.name) dropped", "Reconnecting…", id: id) }
                    } else if Pref.bool(Pref.notifyDrop) {
                        notify("\(v.name) disconnected", v.isInteractive ? "Open VPN Hub to connect again." : "It wasn't you who turned it off.", id: id)
                    }
                }
            }
            let ow = (old[id] ?? "").lowercased().contains("approval"), nw = (new[id] ?? "").lowercased().contains("approval")
            if ow && !nw { notify("\(v.name): approval changed", "Your access is no longer pending. Try connecting.", id: id) }
        }
    }

    func isOn(_ id: String) -> Bool { on(status, id) }

    func phase(_ id: String) -> Phase {
        if jobs[id]?.prompt != nil { return .input }
        let on = isOn(id)
        if let t = transition[id], t.up != on { return t.up ? .connecting : .disconnecting }
        if let j = jobs[id], j.running, !on { return .connecting }
        if on { return .on }
        let s = (status[id] ?? "").lowercased()
        if s.contains("awaiting approval") || s.contains("pending approval") { return .waiting }
        if s.contains("connecting") { return .connecting }
        if s.contains("not ") || s.contains("needs") { return .setup }
        return .off
    }

    var connected: [VPN] { vpns.filter { isOn($0.id) } }

    /// VPNs that can't run alongside `v`: WARP-style exclusives, or two full tunnels.
    func conflicts(for v: VPN) -> [VPN] {
        connected.filter { o in
            o.id != v.id && (v.isExclusive || o.isExclusive || (v.isFullTunnel && o.isFullTunnel))
        }
    }

    func clashes(for id: String) -> [RouteClash] { live.clashes.filter { $0.a == id || $0.b == id } }

    // MARK: actions

    func connect(_ v: VPN, auto: Bool = false) {
        let j = job(v.id)
        guard !j.running else { return }
        if !auto { retries[v.id] = 0 }
        wanted[v.id] = true
        transition[v.id] = (true, Date().addingTimeInterval(20))
        j.start(Engine.command("up", v), title: "Connecting to \(v.name)")
        poke()
    }

    func connectAfterClearing(_ v: VPN) {
        let others = conflicts(for: v)
        for o in others { disconnect(o) }
        job(v.id).log("Disconnecting \(others.map(\.name).joined(separator: ", ")) first", .info)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.connect(v) }
    }

    func disconnect(_ v: VPN) {
        let j = job(v.id)
        wanted[v.id] = false
        transition[v.id] = (false, Date().addingTimeInterval(15))
        if j.running {
            j.log("Disconnecting…", .info)
            j.interrupt()
            afterExit[v.id] = { [weak self] in
                guard let self, self.isOn(v.id) else { return }
                self.job(v.id).start(Engine.command("down", v), title: "Disconnecting \(v.name)")
            }
        } else {
            j.start(Engine.command("down", v), title: "Disconnecting \(v.name)")
        }
        poke()
    }

    func toggle(_ v: VPN) {
        let p = phase(v.id)
        if p.busy || p == .input { cancel(v) }
        else if p == .on { disconnect(v) }
        else if conflicts(for: v).isEmpty { connect(v) }
        else { connectAfterClearing(v) }
    }

    func cancel(_ v: VPN) {
        transition[v.id] = nil
        job(v.id).log("Cancelled", .warn)
        job(v.id).interrupt()
    }

    func disconnectAll() {
        for v in vpns where isOn(v.id) || (jobs[v.id]?.running ?? false) { disconnect(v) }
    }

    var runningJobs: [VPN] { vpns.filter { jobs[$0.id]?.running ?? false } }

    func poke() {
        for t in [1.5, 4.0, 8.0, 14.0] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.refresh() } }
    }

    func show(_ id: String? = nil) {
        if let id { UserDefaults.standard.set(id, forKey: "selectedVPN"); focus = id }
        NSApp.setActivationPolicy(.regular)
        openMain?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func flash(_ s: String) {
        withAnimation(.snappy) { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { if self.toast == s { withAnimation(.snappy) { self.toast = nil } } }
    }

    // MARK: notifications

    func notify(_ title: String, _ body: String, id: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.userInfo = ["vpn": id]
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        let id = r.notification.request.content.userInfo["vpn"] as? String
        await MainActor.run { self.show(id) }
    }

    // MARK: shared status (read by TermDeck) and vpnhub:// links

    private var lastStatusJSON = Data()
    private func writeStatusFile() {
        let list: [[String: Any]] = vpns.map { v in
            ["id": v.id, "name": v.name, "client": v.client, "group": v.group,
             "phase": phase(v.id).key, "connected": isOn(v.id), "status": status[v.id] ?? ""]
        }
        guard let d = try? JSONSerialization.data(withJSONObject: ["vpns": list], options: [.sortedKeys]), d != lastStatusJSON else { return }
        lastStatusJSON = d
        var out = d
        if var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            o["updated"] = ISO8601DateFormatter().string(from: Date())
            out = (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])) ?? d
        }
        try? out.write(to: Paths.status, options: .atomic)
    }

    /// vpnhub://connect/office, vpnhub://disconnect/office, vpnhub://show/office, vpnhub://toggle/office
    func handle(_ url: URL) {
        guard url.scheme == "vpnhub" else { return }
        let action = url.host ?? "show"
        let id = url.pathComponents.dropFirst().first
        let v = id.flatMap { Store.shared.vpn($0) }
        switch action {
        case "connect":
            guard let v else { show(); return }
            if v.isInteractive { show(v.id) }
            if !isOn(v.id) { conflicts(for: v).isEmpty ? connect(v) : connectAfterClearing(v) }
        case "disconnect":
            if let v { disconnect(v) }
        case "toggle":
            if let v { if v.isInteractive { show(v.id) }; toggle(v) }
        default:
            show(v?.id)
        }
    }
}
