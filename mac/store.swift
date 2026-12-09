// VPN Hub data: per-VPN details live in ~/Library/Application Support/VPN Hub/vpns.json
// (seeded from vpns.default.json in the app bundle) and are edited in the app.
// No passwords in here: each "where" points to the pinned Slack message that holds it.
import SwiftUI
import AppKit

// MARK: - Types

struct Detail: Hashable, Codable { var k: String; var v: String }
struct Link: Hashable, Codable { var title: String; var url: String; var icon: String }
struct SiteInfo: Hashable, Codable { var name: String; var lat: Double; var lon: Double }
struct ProbeInfo: Hashable, Codable { var host: String; var port: Int; var label: String }

struct VPN: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var client: String
    var group: String
    var symbol: String
    var tint: [String]                 // hex, first is the main colour
    var steps: [String]
    var access: [Detail]               // VPN endpoint, user, where the password is
    var servers: [Detail]              // what you reach once connected
    var links: [Link]
    var people: [Detail]
    var tips: [String]
    var interactive: Bool?             // asks for usernames/passwords/codes
    var exclusive: Bool?               // can't share the Mac with any other VPN (WARP)
    var fullTunnel: Bool?              // sends all your traffic through the VPN
    var splitTunnel: Bool?             // only the customer's networks go through it
    var autoReconnect: Bool?
    var site: SiteInfo?                // where the customer's network is (map)
    var probe: ProbeInfo?              // what to ping for latency
    var connect: [String: String]?     // engine settings: "type" (shared/templates.json) + its fields
    var tunnelIP: String?              // optional start of the tunnel's address (e.g. "10.8.0."), pins its interface

    var engineType: String? { connect?["type"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The VPN type: the engine's, or for older entries a guess from the client label.
    var kind: String {
        if let t = engineType { return t }
        let c = client.lowercased()
        let words: [(String, [String])] = [("wireguard", ["wireguard"]), ("warp", ["warp"]), ("netbird", ["netbird"]),
            ("globalprotect", ["globalprotect"]), ("openconnect", ["openconnect", "anyconnect", "ivanti", "pulse"])]
        return words.first { $0.1.contains(where: c.contains) }?.0 ?? "app"
    }

    var colors: [Color] { (tint.isEmpty ? ["#6D4AFF"] : tint).map(Color.init(hex:)) }
    var isExclusive: Bool { exclusive ?? false }
    var isFullTunnel: Bool { fullTunnel ?? false }
    var isSplitTunnel: Bool { splitTunnel ?? false }
    var isInteractive: Bool { interactive ?? false }
    var reconnects: Bool { autoReconnect ?? false }

    static func == (a: VPN, b: VPN) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

extension Color {
    init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        let v = UInt32(s, radix: 16) ?? 0x6D4AFF
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

// MARK: - Paths

enum Paths {
    static let dir: URL = {
        // VPNHUB_DATA_DIR lets a test run use a scratch folder instead of the real data.
        let env = ProcessInfo.processInfo.environment["VPNHUB_DATA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let u = env.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VPN Hub")
        try? FileManager.default.createDirectory(at: u.appendingPathComponent("logs"), withIntermediateDirectories: true)
        return u
    }()
    static var data: URL { dir.appendingPathComponent("vpns.json") }
    static var history: URL { dir.appendingPathComponent("history.json") }
    static var status: URL { dir.appendingPathComponent("status.json") }
    static func log(_ id: String) -> URL { dir.appendingPathComponent("logs/\(id).json") }
}

// MARK: - Store

final class Store: ObservableObject {
    static let shared = Store()
    @Published private(set) var vpns: [VPN] = []
    @Published var loadError: String?

    init() { load() }

    func load() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Paths.data.path),
           let seed = Bundle.main.url(forResource: "vpns.default", withExtension: "json") {
            try? fm.copyItem(at: seed, to: Paths.data)
        }
        do {
            let d = try Data(contentsOf: Paths.data)
            vpns = try JSONDecoder().decode([VPN].self, from: d)
            loadError = nil
        } catch {
            loadError = "Couldn't read vpns.json: \(error.localizedDescription)"
            if vpns.isEmpty, let seed = Bundle.main.url(forResource: "vpns.default", withExtension: "json"),
               let d = try? Data(contentsOf: seed), let v = try? JSONDecoder().decode([VPN].self, from: d) { vpns = v }
        }
    }

    func save(_ v: VPN) {
        if let i = vpns.firstIndex(where: { $0.id == v.id }) { vpns[i] = v } else { vpns.append(v) }
        write()
    }

    private func write() {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let d = try? e.encode(vpns) else { return }
        // keep one backup of the previous file
        let bak = Paths.dir.appendingPathComponent("vpns.backup.json")
        try? FileManager.default.removeItem(at: bak)
        try? FileManager.default.copyItem(at: Paths.data, to: bak)
        try? d.write(to: Paths.data, options: .atomic)
    }

    func vpn(_ id: String) -> VPN? { vpns.first { $0.id == id } }

    func remove(_ id: String) {
        vpns.removeAll { $0.id == id }
        write()
    }

    /// A free id based on a name ("Office VPN" -> "office-vpn", "office-vpn-2", …).
    func newID(_ name: String) -> String {
        var base = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce("") { $0 + String($1) }
        while base.contains("--") { base = base.replacingOccurrences(of: "--", with: "-") }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "vpn" }
        var id = base, n = 2
        while vpn(id) != nil { id = "\(base)-\(n)"; n += 1 }
        return id
    }

    // MARK: profiles (.vpnhub files teammates hand each other; never passwords)

    func exportProfile(_ v: VPN, to url: URL) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try e.encode(v).write(to: url, options: .atomic)
    }

    /// Imports one VPN or an array of them. Existing ids are kept: imports get a fresh id.
    @discardableResult
    func importProfile(from url: URL) throws -> [VPN] {
        let d = try Data(contentsOf: url)
        let list: [VPN]
        if let many = try? JSONDecoder().decode([VPN].self, from: d) { list = many }
        else { list = [try JSONDecoder().decode(VPN.self, from: d)] }
        var added: [VPN] = []
        for var v in list {
            if vpn(v.id) != nil { v.id = newID(v.name) }
            vpns.append(v); added.append(v)
        }
        write()
        return added
    }
}

// MARK: - Connection templates (shared/templates.json, bundled)

struct TemplateField: Codable, Hashable {
    var key: String
    var label: String
    var hint: String?
    var kind: String?          // "file" | "choice" | nil (text)
    var choices: [String]?
    var `default`: String?
    var optional: Bool?
    var isOptional: Bool { optional ?? false }
}

struct TemplateInstall: Codable, Hashable {
    var kind: String           // appstore | pkg | brew | portal | file | winget | page
    var url: String?
    var formula: String?
    var note: String?
    var path: String?
    var page: String?
}

struct TemplatePlatform: Codable, Hashable {
    var detect: [String]?
    var install: TemplateInstall?
}

struct Template: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var summary: String
    var symbol: String
    var tint: [String]
    var interactive: Bool?
    var fields: [TemplateField]
    var mac: TemplatePlatform?

    var colors: [Color] { tint.map(Color.init(hex:)) }

    /// Installed on this Mac? (nil = can't tell, e.g. "Other VPN app" until an app name is known)
    func detected(app: String? = nil) -> Bool? {
        if id == "app" {
            guard let a = app, !a.isEmpty else { return nil }
            return ["/Applications/\(a).app", NSHomeDirectory() + "/Applications/\(a).app"].contains { FileManager.default.fileExists(atPath: $0) }
        }
        guard let d = mac?.detect, !d.isEmpty else { return nil }
        return d.contains { FileManager.default.fileExists(atPath: $0) }
    }
}

enum Templates {
    static let all: [Template] = {
        struct File: Codable { var types: [Template] }
        guard let u = Bundle.main.url(forResource: "templates", withExtension: "json"),
              let d = try? Data(contentsOf: u), let f = try? JSONDecoder().decode(File.self, from: d) else { return [] }
        return f.types
    }()
    static func get(_ id: String?) -> Template? { all.first { $0.id == id } }
}

// MARK: - Engine: bundled vpnctl for VPNs with a `connect` block, legacy ~/.local/bin/vpn otherwise

enum Engine {
    static let legacy = NSHomeDirectory() + "/.local/bin/vpn"
    static var vpnctl: String { Bundle.main.path(forResource: "vpnctl", ofType: nil) ?? "" }
    static var hasLegacy: Bool { FileManager.default.isExecutableFile(atPath: legacy) }

    /// "id|type|key=value|…" (values lose any "|" or newline so they can't break the spec).
    static func spec(_ v: VPN) -> String {
        let c = v.connect ?? [:]
        let clean: (String) -> String = { $0.replacingOccurrences(of: "|", with: "").replacingOccurrences(of: "\n", with: " ") }
        let rest = c.filter { $0.key != "type" && !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { "\(clean($0.key))=\(clean($0.value))" }
        return ([clean(v.id), clean(v.engineType ?? "")] + rest).joined(separator: "|")
    }

    /// Script + arguments for bash to run an action ("up" / "down") on a VPN.
    static func command(_ action: String, _ v: VPN) -> [String] {
        v.engineType != nil ? [vpnctl, action, spec(v)] : [legacy, action, v.id]
    }

    static func install(_ type: String, _ fields: [String: String]) -> [String] {
        [vpnctl, "install", type] + fields.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.replacingOccurrences(of: "\n", with: " "))" }
    }

    /// Status for every VPN: one "id state" line per VPN, merged from both engines.
    static func statusLines(_ list: [VPN]) -> String {
        var out = ""
        let modern = list.filter { $0.engineType != nil }
        if !modern.isEmpty, !vpnctl.isEmpty { out += shell([vpnctl, "status"] + modern.map(spec)) }
        if list.contains(where: { $0.engineType == nil }), hasLegacy {
            // The old script also reports VPNs that now have their own engine settings; drop those
            // lines, or its view would override the engine's.
            let own = Set(modern.map(\.id))
            out += "\n" + shell([legacy, "status"]).split(separator: "\n")
                .filter { !own.contains(String($0.split(separator: " ").first ?? "")) }.joined(separator: "\n")
        }
        return out
    }
}

/// All VPNs (main thread).
var vpns: [VPN] { Store.shared.vpns }

// MARK: - History

struct HistoryEntry: Codable, Identifiable, Hashable {
    enum Result: String, Codable { case connected, dropped, failed, cancelled }
    var id = UUID()
    var vpn: String
    var start: Date
    var end: Date?
    var result: Result
    var note: String = ""
    var duration: TimeInterval? { end.map { $0.timeIntervalSince(start) } }
}

final class History: ObservableObject {
    static let shared = History()
    @Published private(set) var entries: [HistoryEntry] = []

    init() {
        if let d = try? Data(contentsOf: Paths.history),
           let e = try? JSONDecoder.iso.decode([HistoryEntry].self, from: d) { entries = e }
    }

    func add(_ e: HistoryEntry) {
        entries.insert(e, at: 0)
        if entries.count > 500 { entries.removeLast(entries.count - 500) }
        if let d = try? JSONEncoder.iso.encode(entries) { try? d.write(to: Paths.history, options: .atomic) }
    }

    func last(_ id: String, _ n: Int = 40) -> [HistoryEntry] { Array(entries.filter { $0.vpn == id }.prefix(n)) }
}

extension JSONEncoder { static let iso: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }() }
extension JSONDecoder { static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }() }

// MARK: - Preferences

enum Pref {
    static let notifyConnect = "notifyConnect"
    static let notifyDrop = "notifyDrop"
    static let notifyInput = "notifyInput"
    static let startHidden = "startHidden"
    static let showDock = "showDock"
    static let rememberAnswers = "rememberAnswers"

    static func bool(_ k: String, _ def: Bool = true) -> Bool {
        UserDefaults.standard.object(forKey: k) as? Bool ?? def
    }
}

// MARK: - Open at login (a LaunchAgent; works for a self-signed app)

enum LoginItem {
    static let label = "com.rohalabs.vpnhub.login"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var enabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func set(_ on: Bool) {
        if on {
            let exe = Bundle.main.executablePath ?? (NSHomeDirectory() + "/Applications/VPN Hub.app/Contents/MacOS/VPN Hub")
            let dict: [String: Any] = ["Label": label, "ProgramArguments": [exe, "--login"], "RunAtLoad": true,
                                       "ProcessType": "Interactive"]
            try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            (dict as NSDictionary).write(to: plist, atomically: true)
        } else {
            try? FileManager.default.removeItem(at: plist)
        }
    }
}
