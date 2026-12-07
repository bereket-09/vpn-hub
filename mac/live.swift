// Live connection stats for VPN Hub: tunnel IP, exit IP + location, latency, throughput, uptime.
import SwiftUI
import Charts
import Foundation
import CoreLocation

struct Geo: Codable, Equatable {
    var ip = "…", city = "", region = "", country = "", org = ""
    var lat: Double? = nil, lon: Double? = nil
    static func flag(_ code: String) -> String {
        guard code.count == 2 else { return "🌐" }
        return code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
    }
    var flag: String { Geo.flag(country) }
    var place: String { [city, country.isEmpty ? "" : countryName(country)].filter { !$0.isEmpty }.joined(separator: ", ") }
    var coord: CLLocationCoordinate2D? { lat.flatMap { la in lon.map { CLLocationCoordinate2D(latitude: la, longitude: $0) } } }
    /// "AS37133 SAFARICOM TELECOMMUNICATIONS ETHIOPIA PLC" -> "Safaricom Telecommunications Ethiopia"
    var provider: String {
        var o = org.replacingOccurrences(of: #"^AS\d+\s*"#, with: "", options: .regularExpression)
        o = o.replacingOccurrences(of: #"[,\s]+(PLC|LTD|LLC|INC|S\.?A\.?|GMBH|LIMITED|CORP(ORATION)?)\.?$"#, with: "",
                                   options: [.regularExpression, .caseInsensitive])
        if o == o.uppercased() { o = o.capitalized.replacingOccurrences(of: "Aws", with: "AWS") }
        return o
    }
}

struct Tunnel { var iface: String; var ip: String; var rx: Double = 0; var tx: Double = 0 }

private func run(_ path: String, _ args: [String]) -> (String, Int32) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let o = Pipe(); p.standardOutput = o; p.standardError = Pipe()
    do { try p.run() } catch { return ("", -1) }
    let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (String(data: d, encoding: .utf8) ?? "", p.terminationStatus)
}

final class Live: ObservableObject {
    @Published var geo = Geo()
    /// Where you are without any VPN (learned while nothing is connected), for the map's "You" pin.
    @Published var home: Geo? = UserDefaults.standard.data(forKey: "homeGeo").flatMap { try? JSONDecoder().decode(Geo.self, from: $0) }
    /// Set by the model: true while no VPN is connected, so the next lookup is "home".
    var direct = false
    @Published var tunnels: [String: Tunnel] = [:]
    @Published var latency: [String: Int] = [:]          // ms; -1 = no answer
    @Published var history: [String: [Double]] = [:]     // bytes/s, last 60 samples (2 s each)
    @Published var since: [String: Date] = [:]
    @Published var latHistory: [String: [Int]] = [:]     // last 40 probes per VPN (-1 = no reply)
    /// Routes that two connected VPNs both claim, e.g. "10.10.0.0/16".
    @Published var clashes: [RouteClash] = []
    /// VPN currently holding the default route (full tunnel), if any.
    @Published var defaultVia: String?
    var active: () -> Set<String> = { [] }
    var probesFor: () -> [String: ProbeInfo] = { [:] }
    var kindsFor: () -> [String: (String, String)] = { [:] }   // id -> (VPN type, tunnel IP prefix)
    /// Window on screen? When not, sample less often to save battery.
    var visible = true

    private let q = DispatchQueue(label: "vpnhub.live")
    private var last: [String: (rx: Double, tx: Double, at: Date)] = [:]
    private var timer: Timer?
    private var tick = 0
    private var lastActive: Set<String> = []

    init() {
        fetchGeo()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
    }

    // Location lookups are rate-limited by the free services, so: check the bare IP
    // (cheap), and only look up the location when the IP changes. Results are cached per IP.
    private var geoCache: [String: Geo] = UserDefaults.standard.data(forKey: "geoCache")
        .flatMap { try? JSONDecoder().decode([String: Geo].self, from: $0) } ?? [:]
    private var geoBusy = false

    func fetchGeo(force: Bool = false) {
        guard !geoBusy else { return }
        geoBusy = true
        Task.detached(priority: .utility) {
            var ip = await Live.text("https://api.ipify.org")
            if ip == nil { ip = await Live.text("https://icanhazip.com") }
            let current = await MainActor.run { self.geo }
            guard let ip, ip.range(of: #"^[0-9a-fA-F:.]+$"#, options: .regularExpression) != nil else {
                await MainActor.run {
                    if current.ip == "…" { self.geo = Geo(ip: "offline") }
                    self.geoBusy = false
                }
                return
            }
            if !force, ip == current.ip, current.coord != nil { await MainActor.run { self.geoBusy = false }; return }
            var g = await MainActor.run { self.geoCache[ip] }
            if g == nil || force { g = await Live.lookup(ip) ?? g }
            let found = g ?? Geo(ip: ip)
            await MainActor.run {
                if found.coord != nil {
                    self.geoCache[ip] = found
                    if self.geoCache.count > 50 { self.geoCache.removeValue(forKey: self.geoCache.keys.first!) }
                    if let d = try? JSONEncoder().encode(self.geoCache) { UserDefaults.standard.set(d, forKey: "geoCache") }
                }
                withAnimation(.snappy) { self.geo = found }
                if self.direct, found.coord != nil, found != self.home {
                    self.home = found
                    if let d = try? JSONEncoder().encode(found) { UserDefaults.standard.set(d, forKey: "homeGeo") }
                }
                self.geoBusy = false
            }
        }
    }

    private static func json(_ url: String) async -> [String: Any]? {
        guard let u = URL(string: url) else { return nil }
        var r = URLRequest(url: u); r.timeoutInterval = 6
        guard let (d, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    private static func text(_ url: String) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var r = URLRequest(url: u); r.timeoutInterval = 5
        guard let (d, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// ipinfo.io, then ipwho.is, then ipapi.co.
    private static func lookup(_ ip: String) async -> Geo? {
        if let j = await json("https://ipinfo.io/\(ip)/json"), j["city"] != nil {
            let loc = (j["loc"] as? String ?? "").split(separator: ",").compactMap { Double($0) }
            return Geo(ip: ip, city: j["city"] as? String ?? "", region: j["region"] as? String ?? "",
                       country: j["country"] as? String ?? "", org: j["org"] as? String ?? "",
                       lat: loc.count == 2 ? loc[0] : nil, lon: loc.count == 2 ? loc[1] : nil)
        }
        if let j = await json("https://ipwho.is/\(ip)"), j["success"] as? Bool == true {
            let conn = j["connection"] as? [String: Any]
            return Geo(ip: ip, city: j["city"] as? String ?? "", region: j["region"] as? String ?? "",
                       country: j["country_code"] as? String ?? "", org: conn?["org"] as? String ?? conn?["isp"] as? String ?? "",
                       lat: j["latitude"] as? Double, lon: j["longitude"] as? Double)
        }
        if let j = await json("https://ipapi.co/\(ip)/json"), j["error"] == nil, j["city"] != nil {
            return Geo(ip: ip, city: j["city"] as? String ?? "", region: j["region"] as? String ?? "",
                       country: j["country_code"] as? String ?? "", org: j["org"] as? String ?? "",
                       lat: j["latitude"] as? Double, lon: j["longitude"] as? Double)
        }
        return nil
    }

    private func sample() {
        tick += 1
        if !visible && tick % 5 != 0 { return }
        let act = active()
        let probes = probesFor()
        let kinds = kindsFor()
        let routesNow = tick % 5 == 0 || tick < 3
        if act != lastActive { lastActive = act; DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.fetchGeo() } }
        if tick % 30 == 0 { fetchGeo() }
        let probeNow = visible ? tick % 3 == 1 : true
        q.async {
            let found = self.detect(act, kinds)
            let now = Date()
            var out: [String: Tunnel] = [:]
            for (id, var t) in found {
                if let b = self.bytes(t.iface) {
                    if let p = self.last[t.iface] {
                        let dt = now.timeIntervalSince(p.at)
                        if dt > 0 { t.rx = max(0, (b.0 - p.rx) / dt); t.tx = max(0, (b.1 - p.tx) / dt) }
                    }
                    self.last[t.iface] = (b.0, b.1, now)
                }
                out[id] = t
            }
            var lat: [String: Int] = [:]
            if probeNow { for id in act { if let pr = probes[id] { lat[id] = self.probe(pr.host, pr.port) } } }
            let routes = routesNow ? self.routes(out) : nil
            DispatchQueue.main.async {
                self.tunnels = out
                if let routes {
                    if routes.clashes != self.clashes { self.clashes = routes.clashes }
                    if routes.defaultVia != self.defaultVia { self.defaultVia = routes.defaultVia }
                }
                for id in act {
                    let t = out[id]
                    var h = self.history[id] ?? []
                    h.append((t?.rx ?? 0) + (t?.tx ?? 0)); if h.count > 60 { h.removeFirst(h.count - 60) }
                    self.history[id] = h
                    if self.since[id] == nil { self.since[id] = Date() }
                }
                for k in Array(self.since.keys) where !act.contains(k) { self.since[k] = nil; self.history[k] = nil }
                if probeNow {
                    for k in Array(self.latency.keys) where !act.contains(k) { self.latency[k] = nil }
                    for (k, v) in lat {
                        self.latency[k] = v
                        var h = self.latHistory[k] ?? []
                        h.append(v); if h.count > 40 { h.removeFirst(h.count - 40) }
                        self.latHistory[k] = h
                    }
                    for k in Array(self.latHistory.keys) where !act.contains(k) { self.latHistory[k] = nil }
                }
            }
        }
    }

    // Which networks each tunnel routes, and where two connected VPNs overlap.
    private func routes(_ tunnels: [String: Tunnel]) -> (clashes: [RouteClash], defaultVia: String?) {
        let byIface = Dictionary(tunnels.map { ($0.value.iface, $0.key) }, uniquingKeysWith: { a, _ in a })
        var nets: [String: [Net]] = [:]
        var def: String?
        for line in run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).0.split(separator: "\n") {
            let c = line.split(separator: " ", omittingEmptySubsequences: true)
            guard c.count >= 4, let id = byIface[String(c[3])] else { continue }
            if c[0] == "default" || c[0] == "0/1" || c[0] == "128.0/1" { def = id; continue }
            if let n = Net(String(c[0])), n.bits >= 8, n.bits < 32 { nets[id, default: []].append(n) }
        }
        var out: [RouteClash] = []
        let ids = nets.keys.sorted()
        for (i, a) in ids.enumerated() {
            for b in ids[(i + 1)...] {
                for x in nets[a]! { for y in nets[b]! where x.overlaps(y) {
                    let wide = x.bits <= y.bits ? x : y
                    if !out.contains(where: { $0.net == wide.text && Set([$0.a, $0.b]) == Set([a, b]) }) {
                        out.append(RouteClash(a: a, b: b, net: wide.text))
                    }
                } }
            }
        }
        return (out, def)
    }

    // Map tunnel interfaces to VPNs.
    private func detect(_ act: Set<String>, _ kinds: [String: (String, String)]) -> [String: Tunnel] {
        var ifs: [(String, String)] = []
        var cur = ""
        for line in run("/sbin/ifconfig", []).0.split(separator: "\n") {
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") { cur = String(line.split(separator: ":").first ?? "") }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("inet "), cur.hasPrefix("utun") || cur.hasPrefix("gpd") || cur.hasPrefix("ipsec") {
                let ip = String(t.split(separator: " ")[1])
                if !ip.hasPrefix("127.") { ifs.append((cur, ip)) }
            }
        }
        let on = act.sorted()
        var m: [String: Tunnel] = [:]
        func free(_ kind: String) -> String? { on.first { kinds[$0]?.0 == kind && m[$0] == nil } }
        var nbIP = ""
        if on.contains(where: { kinds[$0]?.0 == "netbird" }) {
            let s = run("/opt/homebrew/bin/netbird", ["status"]).0
            if let r = s.range(of: #"NetBird IP:\s*([\d.]+)"#, options: .regularExpression) {
                nbIP = String(s[r]).components(separatedBy: CharacterSet(charactersIn: " :")).last ?? ""
            }
        }
        for (name, ip) in ifs {
            let o = ip.split(separator: ".").compactMap { Int($0) }
            let cgnat = o.count == 4 && o[0] == 100
            var id: String?
            if let pinned = on.first(where: { let p = kinds[$0]?.1 ?? ""; return !p.isEmpty && ip.hasPrefix(p) && m[$0] == nil }) { id = pinned }
            else if name.hasPrefix("gpd") { id = free("globalprotect") }
            else if !nbIP.isEmpty && ip == nbIP { id = free("netbird") }
            else if cgnat && (96...111).contains(o[1]), let w = free("warp") { id = w }
            else if cgnat && (64...127).contains(o[1]), let n = free("netbird") { id = n }
            else { id = free("openconnect") ?? free("wireguard") }
            if let id, m[id] == nil { m[id] = Tunnel(iface: name, ip: ip) }
        }
        return m
    }

    private func bytes(_ iface: String) -> (Double, Double)? {
        let out = run("/usr/sbin/netstat", ["-ib", "-I", iface]).0
        guard let l = out.split(separator: "\n").first(where: { $0.contains("<Link#") }) else { return nil }
        let p = l.split(separator: " ", omittingEmptySubsequences: true)
        guard p.count >= 7, let rx = Double(p[p.count - 5]), let tx = Double(p[p.count - 2]) else { return nil }
        return (rx, tx)
    }

    private func probe(_ host: String, _ port: Int) -> Int {
        if port == 0 {
            let (o, _) = run("/sbin/ping", ["-c", "1", "-t", "2", host])
            if let r = o.range(of: #"time=([\d.]+)"#, options: .regularExpression),
               let v = Double(o[r].dropFirst(5)) { return Int(v.rounded()) }
            return -1
        }
        let start = Date()
        let (_, code) = run("/usr/bin/nc", ["-z", "-G", "3", host, String(port)])
        return code == 0 ? Int(Date().timeIntervalSince(start) * 1000) : -1
    }
}

struct RouteClash: Equatable, Hashable { let a: String; let b: String; let net: String }

/// An IPv4 network as netstat prints it: "10.10/16", "10.8.0/24", "172.16.1.105".
struct Net {
    let addr: UInt32; let bits: Int
    init?(_ s: String) {
        let parts = s.split(separator: "/")
        let oct = parts[0].split(separator: ".").compactMap { UInt32($0) }
        guard !oct.isEmpty, oct.count <= 4, oct.allSatisfy({ $0 < 256 }) else { return nil }
        var a: UInt32 = 0
        for i in 0..<4 { a = a << 8 | (i < oct.count ? oct[i] : 0) }
        let b = parts.count > 1 ? Int(parts[1]) ?? 32 : (oct.count == 4 ? 32 : oct.count * 8)
        addr = a; bits = max(0, min(32, b))
    }
    var mask: UInt32 { bits == 0 ? 0 : ~UInt32(0) << UInt32(32 - bits) }
    func overlaps(_ o: Net) -> Bool { let m = bits < o.bits ? mask : o.mask; return addr & m == o.addr & m }
    var text: String { "\(addr >> 24).\(addr >> 16 & 255).\(addr >> 8 & 255).\(addr & 255)/\(bits)" }
}

/// "Good", "Slow" or "Unstable", from recent latency samples.
func latencyQuality(_ h: [Int]) -> (label: String, color: Color)? {
    guard h.count >= 3 else { return nil }
    let fails = h.filter { $0 < 0 }.count
    if Double(fails) / Double(h.count) > 0.2 { return ("Unstable", .red) }
    let ok = h.filter { $0 >= 0 }.sorted()
    guard !ok.isEmpty else { return ("No reply", .red) }
    let median = ok[ok.count / 2]
    let jitter = (ok.last! - ok.first!)
    if median < 150 && jitter < 250 { return ("Good", .green) }
    if median < 350 { return ("Slow", .orange) }
    return ("Very slow", .red)
}

// MARK: - formatting

func rateText(_ b: Double) -> String {
    if b < 1024 { return "\(Int(b)) B/s" }
    if b < 1_048_576 { return String(format: "%.1f KB/s", b / 1024) }
    return String(format: "%.2f MB/s", b / 1_048_576)
}

func durText(_ d: Date) -> String {
    let s = max(0, Int(Date().timeIntervalSince(d)))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \((s % 3600) / 60)m"
}

func latColor(_ ms: Int) -> Color { ms < 0 ? .red : ms < 120 ? .green : ms < 300 ? .orange : .red }

// MARK: - views

struct StatTile<C: View>: View {
    let icon: String; let title: String
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 9, weight: .bold))
                Text(title.uppercased()).font(.system(size: 9, weight: .bold)).tracking(0.7)
            }.foregroundStyle(.secondary)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.primary.opacity(0.035)))
        
    }
}

struct Spark: View {
    let values: [Double]; let tint: Color; var slots = 60
    var body: some View {
        let pts = Array((Array(repeating: 0.0, count: max(0, slots - values.count)) + values).enumerated())
        Chart(pts, id: \.offset) { p in
            AreaMark(x: .value("t", p.offset), y: .value("b", p.element))
                .foregroundStyle(LinearGradient(colors: [tint.opacity(0.35), tint.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                .interpolationMethod(.catmullRom)
            LineMark(x: .value("t", p.offset), y: .value("b", p.element))
                .foregroundStyle(tint).lineStyle(StrokeStyle(lineWidth: 1.5))
                .interpolationMethod(.catmullRom)
        }
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
        .chartXScale(domain: 0...(slots - 1))
    }
}

// Shown only while connected (hero gates it).
struct LiveStrip: View {
    let v: VPN
    @ObservedObject var live: Live
    @ObservedObject private var vis = Model.shared.visibleFlag
    var isSplit: Bool {
        v.isSplitTunnel
    }
    var body: some View {
        let t = live.tunnels[v.id]
        let tint = UI.accent
        TimelineView(.animation(minimumInterval: 1, paused: !vis.value)) { _ in
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 152, maximum: 320), spacing: 12)], spacing: 12) {
                StatTile(icon: "number", title: "VPN IP") {
                    Text(t?.ip ?? "assigning…").font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.7)
                    Text(t.map { "interface \($0.iface)" } ?? "app-managed tunnel")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                StatTile(icon: "globe", title: "Traffic exits in") {
                    HStack(spacing: 8) {
                        FlagBadge(code: live.geo.country, size: 20)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(live.geo.city.isEmpty ? "…" : live.geo.city).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text(live.geo.ip).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                                .textSelection(.enabled).lineLimit(1)
                        }
                    }
                    Text(isSplit ? "Split tunnel · only \(v.name) traffic uses the VPN" : [live.geo.country.isEmpty ? "" : countryName(live.geo.country), live.geo.provider].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                StatTile(icon: "bolt.horizontal.fill", title: "Latency") {
                    if let ms = live.latency[v.id] {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(ms < 0 ? "no reply" : "\(ms)").font(.system(size: 18, weight: .semibold, design: .rounded))
                                .foregroundStyle(latColor(ms)).contentTransition(.numericText(value: Double(ms)))
                                .animation(.snappy, value: ms)
                            if ms >= 0 { Text("ms").font(.system(size: 11)).foregroundStyle(.secondary) }
                            Spacer(minLength: 4)
                            if let q = latencyQuality(live.latHistory[v.id] ?? []) {
                                Text(q.label).font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                                    .background(Capsule().fill(q.color.opacity(0.14))).foregroundStyle(q.color)
                            }
                        }
                    } else { Text("measuring…").font(.system(size: 15, weight: .semibold)) }
                    let lh = (live.latHistory[v.id] ?? []).map { Double(max($0, 0)) }
                    if lh.count > 1 {
                        Spark(values: lh, tint: latColor(live.latency[v.id] ?? 0), slots: 40).frame(height: 18)
                    }
                    Text(v.probe?.label ?? "").font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                StatTile(icon: "clock", title: "Connected for") {
                    Text(live.since[v.id].map(durText) ?? "…")
                        .font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText()).animation(.snappy, value: live.since[v.id].map(durText))
                    Text(live.since[v.id].map { "since " + $0.formatted(date: .omitted, time: .shortened) } ?? "")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                StatTile(icon: "arrow.up.arrow.down", title: "Traffic") {
                    HStack(spacing: 10) {
                        Label(rateText(t?.rx ?? 0), systemImage: "arrow.down")
                        Label(rateText(t?.tx ?? 0), systemImage: "arrow.up")
                    }
                    .font(.system(size: 11, weight: .semibold, design: .monospaced)).labelStyle(.titleAndIcon)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    Spark(values: live.history[v.id] ?? [], tint: tint).frame(height: 22)
                }
            }
        }
    }
}
