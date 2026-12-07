// Server health checks for the Servers tab, and one-click SSH through TermDeck.
import SwiftUI
import AppKit

struct Endpoint: Hashable {
    let host: String
    let port: Int          // 0 = ping
    var key: String { "\(host):\(port)" }
}

private let ipv4 = #"^\d{1,3}(\.\d{1,3}){3}$"#
private func isIPv4(_ s: String) -> Bool { s.range(of: ipv4, options: .regularExpression) != nil }

/// What to check for a detail row: a URL's host/port, an IP (with its port if given).
func endpoint(_ d: Detail) -> Endpoint? {
    let k = d.k.lowercased()
    if k.contains("cred") || k.contains("scheme") || k.contains("user") { return nil }
    let val = Val(d.v)
    guard val.parts.isEmpty else { return nil }
    if let u = val.url, let h = u.host, u.scheme?.hasPrefix("http") == true {
        return Endpoint(host: h, port: u.port ?? (u.scheme == "https" ? 443 : 80))
    }
    guard isIPv4(val.main) else { return nil }
    if let p = val.port.flatMap(Int.init) { return Endpoint(host: val.main, port: p) }
    if k.contains("ssh") { return Endpoint(host: val.main, port: 22) }
    return Endpoint(host: val.main, port: 0)
}

/// An SSH destination for a row: an IP host (with port / user from the row), or ssh-config aliases.
struct SSHTarget: Hashable {
    var host: String
    var port: Int?
    var user: String?
    var command: String {
        var c = "ssh"
        if let port, port != 22 { c += " -p \(port)" }
        return c + " " + (user.map { "\($0)@" } ?? "") + host
    }
}

func sshTarget(_ d: Detail) -> SSHTarget? {
    let val = Val(d.v)
    guard val.parts.isEmpty, val.url == nil, isIPv4(val.main) else { return nil }
    let k = d.k.lowercased()
    let looksSSH = val.port != nil || k.contains("ssh") || k.contains("server") || k.contains("smsc") || k.contains("vm")
        || k.contains("mgmt") || k.contains("monitoring") || k.contains("sdp") || k.contains("gw") || k.contains("dra")
        || k.contains("stp") || k.contains("ots")
    guard looksSSH else { return nil }
    var user: String?
    if let n = val.note, let r = n.range(of: #"user\s+([A-Za-z0-9._<>-]+)"#, options: .regularExpression) {
        let u = String(n[r]).split(separator: " ").last.map(String.init)
        if let u, !u.contains("<") { user = u }
    }
    return SSHTarget(host: val.main, port: val.port.flatMap(Int.init), user: user)
}

enum TermDeckLink {
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "app.termdeck.TermDeck") != nil }
    static var handlesLinks: Bool { NSWorkspace.shared.urlForApplication(toOpen: URL(string: "termdeck://ssh")!) != nil }

    /// Opens the server in TermDeck (its saved session if there is one), or copies the ssh command.
    static func open(_ t: SSHTarget, vpn: String) {
        var c = URLComponents(); c.scheme = "termdeck"; c.host = "ssh"
        var q = [URLQueryItem(name: "host", value: t.host), URLQueryItem(name: "vpn", value: vpn)]
        if let p = t.port { q.append(URLQueryItem(name: "port", value: String(p))) }
        if let u = t.user { q.append(URLQueryItem(name: "user", value: u)) }
        c.queryItems = q
        if handlesLinks, let u = c.url {
            NSWorkspace.shared.open(u)
        } else {
            copy(t.command)
            Model.shared.flash(installed ? "Copied “\(t.command)” — update TermDeck to open it there"
                                         : "Copied “\(t.command)”")
        }
    }
}

struct Health: Equatable { let ok: Bool; let ms: Int; let at: Date }

final class ServerHealth: ObservableObject {
    @Published private(set) var results: [String: Health] = [:]
    @Published private(set) var checking: Set<String> = []
    private var lastRun: [String: Date] = [:]
    private let q = DispatchQueue(label: "vpnhub.health", attributes: .concurrent)

    func check(_ v: VPN, force: Bool = false) {
        if !force, let l = lastRun[v.id], Date().timeIntervalSince(l) < 25 { return }
        lastRun[v.id] = Date()
        let eps = Set(v.servers.compactMap(endpoint))
        for e in eps where !checking.contains(e.key) {
            checking.insert(e.key)
            q.async {
                let h = ServerHealth.probe(e)
                DispatchQueue.main.async {
                    self.checking.remove(e.key)
                    withAnimation(.snappy) { self.results[e.key] = h }
                }
            }
        }
    }

    private static func probe(_ e: Endpoint) -> Health {
        let start = Date()
        let p = Process()
        if e.port == 0 {
            p.executableURL = URL(fileURLWithPath: "/sbin/ping"); p.arguments = ["-c", "1", "-t", "2", e.host]
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nc"); p.arguments = ["-z", "-G", "3", e.host, String(e.port)]
        }
        let o = Pipe(); p.standardOutput = o; p.standardError = Pipe()
        do { try p.run() } catch { return Health(ok: false, ms: -1, at: Date()) }
        let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        var ms = Int(Date().timeIntervalSince(start) * 1000)
        if e.port == 0, let r = out.range(of: #"time=([\d.]+)"#, options: .regularExpression), let v = Double(out[r].dropFirst(5)) {
            ms = Int(v.rounded())
        }
        return Health(ok: p.terminationStatus == 0, ms: ms, at: Date())
    }
}

/// Green / red dot with the time, shown on server rows while the VPN is connected.
struct HealthDot: View {
    let e: Endpoint
    @ObservedObject var health: ServerHealth
    var body: some View {
        let h = health.results[e.key]
        HStack(spacing: 4) {
            if health.checking.contains(e.key) && h == nil {
                ProgressView().controlSize(.mini)
            } else if let h {
                Circle().fill(h.ok ? UI.good : UI.bad).frame(width: 7, height: 7)
                Text(h.ok ? "\(h.ms) ms" : "no reply").font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(h.ok ? Color.secondary : UI.bad)
                    .contentTransition(.numericText())
            }
        }
        .help(h.map { "\(e.port == 0 ? "Ping" : "Port \(e.port)") checked \($0.at.formatted(date: .omitted, time: .standard))" } ?? "")
    }
}
