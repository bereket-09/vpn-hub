// First-run setup, adding connections from templates, and .vpnhub profile import/export.
// Templates come from shared/templates.json (bundled as templates.json); installs run
// `vpnctl install <type>` in the same pty runner as connections, so sudo prompts show in-app.
import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Groups (any names; the two original ones keep their place first)

enum Groups {
    static func ordered(_ list: [VPN]) -> [String] {
        var seen: [String] = []
        for g in ["Work", "Customers"] + list.map(\.group) where !g.isEmpty && !seen.contains(g) && list.contains(where: { $0.group == g }) {
            seen.append(g)
        }
        if list.contains(where: { $0.group.isEmpty }) { seen.append("") }
        return seen
    }
    static func title(_ g: String) -> String { g.isEmpty ? "VPNs" : g }
}

// MARK: - New VPNs from a template

func makeVPN(_ t: Template, name: String, group: String, connect: [String: String]) -> VPN {
    let main = t.fields.first.flatMap { connect[$0.key] }.flatMap { $0.isEmpty ? nil : $0 }
    let steps: [String]
    switch t.id {
    case "wireguard": steps = ["Import your .conf into the WireGuard app once (or set Config file in Edit, ⌘E).", "Click Connect."]
    case "warp": steps = ["Click Connect.", "The first time, the browser opens: sign in to your team (email + one-time code)."]
    case "openconnect": steps = ["Click Connect.", "Answer the prompts here: username, Mac password, VPN password, then any second factor."]
    case "globalprotect": steps = ["Click Connect: VPN Hub opens GlobalProtect on your portal.", "Sign in in the GlobalProtect window."]
    case "netbird": steps = ["Click Connect: the browser opens to sign in.", "A first login may need your admin to approve this device."]
    default: steps = ["Click Connect to open the app, then sign in there."]
    }
    let access = t.fields.compactMap { f -> Detail? in
        guard f.kind != "file", let v = connect[f.key], !v.isEmpty else { return nil }
        return Detail(k: f.label, v: v)
    }
    var c = connect; c["type"] = t.id
    return VPN(id: Store.shared.newID(name), name: name, client: t.name + (main.map { " · \($0)" } ?? ""),
               group: group, symbol: t.symbol, tint: t.tint, steps: steps, access: access, servers: [], links: [],
               people: [], tips: [], interactive: t.interactive, exclusive: t.id == "warp", fullTunnel: nil,
               splitTunnel: nil, autoReconnect: t.interactive == true ? nil : true, site: nil, probe: nil, connect: c)
}

// MARK: - Profiles (.vpnhub = one VPN, or a list, as JSON; never passwords)

enum Profiles {
    static let type = UTType(filenameExtension: "vpnhub") ?? .json

    static func export(_ v: VPN) {
        let p = NSSavePanel()
        p.nameFieldStringValue = "\(v.name).vpnhub"
        p.allowedContentTypes = [type, .json]
        p.message = "Share this with a teammate. It holds no passwords."
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try Store.shared.exportProfile(v, to: u); Model.shared.flash("Exported \(v.name)") }
        catch { Model.shared.flash("Couldn't export: \(error.localizedDescription)") }
    }

    /// Returns the ids that were added.
    @discardableResult
    static func importFiles() -> [String] {
        let p = NSOpenPanel()
        p.allowedContentTypes = [type, .json]
        p.allowsMultipleSelection = true
        p.message = "Choose .vpnhub profiles from your team."
        guard p.runModal() == .OK else { return [] }
        var ids: [String] = []
        for u in p.urls {
            do { ids += try Store.shared.importProfile(from: u).map(\.id) }
            catch { Model.shared.flash("\(u.lastPathComponent) isn't a VPN Hub profile") }
        }
        if !ids.isEmpty {
            Model.shared.flash(ids.count == 1 ? "Imported \(Store.shared.vpn(ids[0])?.name ?? "1 VPN")" : "Imported \(ids.count) VPNs")
            Model.shared.refresh()
        }
        return ids
    }
}

// MARK: - Installer jobs

final class Installer: ObservableObject {
    static let shared = Installer()
    @Published private(set) var jobs: [String: Job] = [:]
    @Published var checked = Date()          // bump to re-run detection

    func job(_ type: String) -> Job {
        if let j = jobs[type] { return j }
        let j = Job(id: "install-\(type)")
        j.onExit = { [weak self] _ in DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.checked = Date() } }
        jobs[type] = j
        return j
    }

    func install(_ t: Template, _ fields: [String: String]) {
        job(t.id).start(Engine.install(t.id, fields), title: "Installing \(t.name)")
    }
}

// MARK: - Small shared pieces

struct TemplateTile: View {
    let t: Template; var size: CGFloat = 34
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill((t.colors.first ?? UI.accent).opacity(0.16))
            .overlay(Image(systemName: t.symbol).font(.system(size: size * 0.44, weight: .semibold)).foregroundStyle(t.colors.first ?? UI.accent))
            .frame(width: size, height: size)
    }
}

/// The template's fields as a form (text, choice or file).
struct ConnectionFields: View {
    let t: Template
    @Binding var values: [String: String]

    func bind(_ f: TemplateField) -> Binding<String> {
        Binding(get: { values[f.key] ?? f.default ?? "" }, set: { values[f.key] = $0 })
    }

    var body: some View {
        ForEach(t.fields, id: \.key) { f in
            VStack(alignment: .leading, spacing: 3) {
                switch f.kind {
                case "choice":
                    Picker(f.label, selection: bind(f)) { ForEach(f.choices ?? [], id: \.self) { Text($0).tag($0) } }
                case "file":
                    LabeledContent(f.label) {
                        HStack {
                            Text(values[f.key].map { ($0 as NSString).lastPathComponent } ?? "None")
                                .foregroundStyle(values[f.key] == nil ? .secondary : .primary).lineLimit(1)
                            Button("Choose…") {
                                let p = NSOpenPanel(); p.canChooseDirectories = false
                                if p.runModal() == .OK, let u = p.url { values[f.key] = u.path }
                            }
                            if values[f.key] != nil { Button("Clear") { values[f.key] = nil } }
                        }
                    }
                default:
                    TextField(f.label + (f.isOptional ? " (optional)" : ""), text: bind(f), prompt: Text(f.hint ?? ""))
                }
                if let h = f.hint, f.kind != nil {
                    Text(h).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }

    static func missing(_ t: Template, _ v: [String: String]) -> Bool {
        t.fields.contains { !$0.isOptional && $0.kind != "file" && (v[$0.key] ?? $0.default ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

/// A compact live log with inline prompt answers (sudo password, portal, …).
struct JobLog: View {
    @ObservedObject var job: Job
    @State private var answer = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(job.lines.suffix(80)) { l in
                            Text(l.text).font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(color(l.kind)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).id(l.id)
                        }
                    }.padding(8)
                }
                .frame(height: 110)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(UI.sunken))
                .onChange(of: job.lines.count) { _, _ in if let l = job.lines.last { proxy.scrollTo(l.id, anchor: .bottom) } }
            }
            if let p = job.prompt {
                HStack(spacing: 8) {
                    Group {
                        if p.secret { SecureField(p.text, text: $answer) } else if !p.enterOnly { TextField(p.text, text: $answer) }
                    }
                    .textFieldStyle(.roundedBorder).focused($focused).onSubmit(send)
                    Button(p.enterOnly ? "Continue" : "Send", action: send).buttonStyle(.borderedProminent)
                }
                .onAppear { focused = true }
            }
        }
    }
    func send() { job.answer(answer); answer = "" }
    func color(_ k: LogLine.Kind) -> Color {
        switch k {
        case .err: UI.bad
        case .warn, .prompt: UI.warn
        case .ok: UI.good
        case .input: UI.accent
        default: .secondary
        }
    }
}

/// One client: installed?, Install button, its log.
struct InstallRow: View {
    let t: Template
    @ObservedObject var installer = Installer.shared
    @State private var portal = ""
    @State private var appName = ""
    @State private var file: String?
    @State private var showLog = false

    var body: some View {
        let job = installer.job(t.id)
        let found = t.detected(app: appName) ?? false
        let _ = installer.checked
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                TemplateTile(t: t, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.name).font(.system(size: 13, weight: .semibold))
                    Text(found ? "Installed" : (t.mac?.install?.note ?? "Not installed yet"))
                        .font(.system(size: 11)).foregroundStyle(found ? UI.good : .secondary).lineLimit(2)
                }
                Spacer()
                if job.running {
                    ProgressView().controlSize(.small)
                    Button("Stop") { job.interrupt() }
                } else if found {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(UI.good).font(.system(size: 17))
                } else {
                    Button("Check again") { installer.checked = Date() }.buttonStyle(.borderless)
                    Button(installLabel) { run() }
                        .buttonStyle(.borderedProminent).disabled(!ready)
                }
            }
            if !found && !job.running {
                if t.id == "globalprotect" {
                    TextField("Your GlobalProtect portal", text: $portal, prompt: Text("vpn.example.com")).textFieldStyle(.roundedBorder)
                }
                if t.id == "app" {
                    HStack {
                        TextField("App name", text: $appName, prompt: Text("SecoClient")).textFieldStyle(.roundedBorder)
                        Button(file == nil ? "Choose installer…" : (file! as NSString).lastPathComponent) {
                            let p = NSOpenPanel(); p.allowedContentTypes = [.init(filenameExtension: "pkg")!, .diskImage, .applicationBundle]
                            if p.runModal() == .OK { file = p.url?.path }
                        }
                    }
                }
            }
            if job.running || showLog || job.prompt != nil { JobLog(job: job) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(UI.raised))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UI.hairline))
        .onChange(of: job.running) { _, r in if r { showLog = true } }
    }

    var installLabel: String {
        switch t.mac?.install?.kind {
        case "appstore": "Open App Store"
        case "file": "Install"
        default: "Install"
        }
    }
    var ready: Bool {
        switch t.id {
        case "globalprotect": !portal.trimmingCharacters(in: .whitespaces).isEmpty
        case "app": file != nil
        default: true
        }
    }
    func run() {
        var f: [String: String] = [:]
        if t.id == "globalprotect" { f["portal"] = portal.trimmingCharacters(in: .whitespaces) }
        if t.id == "app" { f["file"] = file ?? "" }
        Installer.shared.install(t, f)
    }
}

// MARK: - Add a connection

struct AddConnectionView: View {
    var embedded = false
    let onDone: (VPN?) -> Void
    @ObservedObject var store = Store.shared
    @State private var picked: Template?
    @State private var name = ""
    @State private var group = ""
    @State private var values: [String: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let t = picked { TemplateTile(t: t, size: 36) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(picked.map { "New \($0.name) connection" } ?? "Add a connection").font(.system(size: 15, weight: .semibold))
                    Text(picked?.summary ?? "Pick the kind of VPN. Or import a profile a teammate sent you.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
            }.padding(16)
            Divider()
            if let t = picked {
                Form {
                    Section("Name") {
                        TextField("Name", text: $name, prompt: Text("e.g. Office"))
                        GroupField(group: $group)
                    }
                    Section { ConnectionFields(t: t, values: $values) } header: { Text("Connection") } footer: {
                        Text("No passwords here: VPN Hub asks for them when you connect.").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if t.detected(app: values["app"]) == false {
                        Section("Client") { InstallRow(t: t) }
                    }
                }
                .formStyle(.grouped)
            } else {
                ScrollView { TemplateGrid { picked = $0; if name.isEmpty { name = "" } }.padding(16) }
            }
            Divider()
            HStack {
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                if picked != nil { Button("Back") { picked = nil; values = [:] } }
                else {
                    Button("Import profile…") {
                        let ids = Profiles.importFiles()
                        if let id = ids.first { Model.shared.focus = id; onDone(nil) }
                    }
                }
                Spacer()
                if let t = picked {
                    Button("Add") {
                        let n = name.trimmingCharacters(in: .whitespaces)
                        onDone(makeVPN(t, name: n, group: group.trimmingCharacters(in: .whitespaces), connect: values))
                    }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || ConnectionFields.missing(t, values))
                }
            }.padding(14)
        }
        .frame(width: embedded ? nil : 600, height: embedded ? nil : 620)
        .tint(UI.accent)
    }
}

struct GroupField: View {
    @Binding var group: String
    @ObservedObject var store = Store.shared
    var body: some View {
        HStack {
            TextField("Group", text: $group, prompt: Text("e.g. Work (optional)"))
            let gs = Groups.ordered(store.vpns).filter { !$0.isEmpty }
            if !gs.isEmpty {
                Menu { ForEach(gs, id: \.self) { g in Button(g) { group = g } } } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
    }
}

struct TemplateGrid: View {
    var selected: Set<String> = []
    var multi = false
    let pick: (Template) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
            ForEach(Templates.all) { t in
                let on = selected.contains(t.id)
                Button { pick(t) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        TemplateTile(t: t)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(t.name).font(.system(size: 13, weight: .semibold))
                                if t.detected() == true {
                                    Text("installed").font(.system(size: 10, weight: .medium)).foregroundStyle(UI.good)
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Capsule().fill(UI.good.opacity(0.12)))
                                }
                            }
                            Text(t.summary).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        if multi {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 17)).foregroundStyle(on ? UI.accent : Color.secondary.opacity(0.5))
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? UI.accent.opacity(0.08) : UI.raised))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(on ? UI.accent.opacity(0.6) : UI.hairline))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Setup window

struct SetupView: View {
    let onDone: () -> Void
    enum Step: Int, CaseIterable { case welcome, clients, install, connection, prefs, done }
    @State private var step = Step.welcome
    @State private var chosen: Set<String> = Set(Templates.all.filter { $0.detected() == true }.map(\.id))
    @State private var adding = false
    @AppStorage(Pref.notifyConnect) private var notifyConnect = true
    @AppStorage(Pref.notifyDrop) private var notifyDrop = true
    @AppStorage(Pref.startHidden) private var startHidden = true
    @State private var atLogin = LoginItem.enabled
    @ObservedObject var store = Store.shared

    var body: some View {
        if adding {
            // Inline rather than a sheet on a sheet (those swallow clicks on macOS).
            AddConnectionView(embedded: true) { v in
                if let v { store.save(v); Model.shared.focus = v.id; Model.shared.refresh() }
                adding = false
            }
            .frame(width: 680, height: 620)
            .background(UI.canvas)
        } else {
            steps
        }
    }

    var steps: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { s in
                    Capsule().fill(s.rawValue <= step.rawValue ? UI.accent : Color.primary.opacity(0.1))
                        .frame(height: 4)
                }
            }.padding(.horizontal, 24).padding(.top, 18)
            Group {
                switch step {
                case .welcome: welcome
                case .clients: clients
                case .install: install
                case .connection: connection
                case .prefs: prefs
                case .done: done
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(24)
            .id(step)
            Divider()
            HStack {
                if step != .welcome && step != .done { Button("Back") { go(-1) } }
                Spacer()
                if step == .welcome { Button("Not now") { onDone() } }
                Button(nextLabel) { if step == .done { finish() } else { go(1) } }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(step == .clients && chosen.isEmpty)
            }.padding(14)
        }
        .frame(width: 680, height: 620)
        .background(UI.canvas)
        .tint(UI.accent)
    }

    var nextLabel: String {
        switch step {
        case .welcome: "Get started"
        case .connection: store.vpns.isEmpty ? "Skip for now" : "Continue"
        case .done: "Open VPN Hub"
        default: "Continue"
        }
    }
    func go(_ d: Int) { step = Step(rawValue: step.rawValue + d) ?? step }
    func finish() {
        UserDefaults.standard.set(true, forKey: "setupDone")
        onDone()
    }

    func header(_ title: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 20, weight: .semibold))
            Text(sub).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.bottom, 14)
    }

    var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "shield.lefthalf.filled").font(.system(size: 44, weight: .semibold)).foregroundStyle(UI.accent)
                .frame(width: 76, height: 76).background(Circle().fill(UI.accent.opacity(0.12)))
            header("Welcome to VPN Hub", "All your VPNs in one window: connect, see where your traffic goes, and answer passwords and codes right here instead of in a Terminal.")
            VStack(alignment: .leading, spacing: 10) {
                bullet("square.and.arrow.down", "Installs the VPN apps you need (WireGuard, Cloudflare WARP, OpenConnect, GlobalProtect, NetBird…)")
                bullet("plus.circle", "Adds your connections, or imports a profile from your team")
                bullet("key", "Never stores passwords: it asks when it needs one")
            }
        }
    }
    func bullet(_ icon: String, _ s: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(UI.accent).frame(width: 18)
            Text(s).font(.system(size: 13))
        }
    }

    var clients: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Which VPNs do you use?", "Pick every kind you need. Ones already on this Mac are ticked.")
            ScrollView {
                TemplateGrid(selected: chosen, multi: true) { t in
                    if chosen.contains(t.id) { chosen.remove(t.id) } else { chosen.insert(t.id) }
                }
            }
        }
    }

    var install: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Install the apps", "VPN Hub downloads and installs each one. When macOS needs your password it asks here.")
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(Templates.all.filter { chosen.contains($0.id) }) { t in InstallRow(t: t) }
                }
            }
        }
    }

    var connection: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Add your connections", "Add one yourself, or import the .vpnhub profiles your team shares (no passwords inside).")
            HStack(spacing: 12) {
                bigButton("plus", "Add a connection", "Gateway, portal or tunnel name") { adding = true }
                bigButton("square.and.arrow.down", "Import profile…", "From a .vpnhub file") { Profiles.importFiles() }
            }
            if !store.vpns.isEmpty {
                Text("Your connections").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 20).padding(.bottom, 6)
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.vpns) { v in
                            HStack(spacing: 10) {
                                Tile(v: v, size: 26)
                                Text(v.name).font(.system(size: 13, weight: .medium))
                                Text(v.client).font(.system(size: 11)).foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(UI.raised))
                        }
                    }
                }
            }
        }
    }
    func bigButton(_ icon: String, _ title: String, _ sub: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(UI.accent)
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(sub).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(UI.raised))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UI.hairline))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    var prefs: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Running in the background", "VPN Hub lives in the menu bar, so you can switch VPNs without opening the window.")
            Form {
                Toggle("Open VPN Hub when you log in", isOn: $atLogin).onChange(of: atLogin) { _, v in LoginItem.set(v) }
                Toggle("Start in the menu bar only", isOn: $startHidden).disabled(!atLogin)
                Toggle("Tell me when a VPN connects", isOn: $notifyConnect)
                Toggle("Tell me when a VPN drops", isOn: $notifyDrop)
            }
            .formStyle(.grouped).scrollDisabled(true)
        }
    }

    var done: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "checkmark").font(.system(size: 36, weight: .bold)).foregroundStyle(UI.good)
                .frame(width: 76, height: 76).background(Circle().fill(UI.good.opacity(0.12)))
            header("You're set", store.vpns.isEmpty
                   ? "Add a connection any time with + in the sidebar (⌘N), or import a profile."
                   : "Pick a VPN in the sidebar and click Connect. Its passwords and codes are asked for right in the window.")
            Text("Run this again from Settings → Set up VPN Hub.").font(.system(size: 11.5)).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Empty main window

struct EmptyState: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "shield.lefthalf.filled").font(.system(size: 40, weight: .semibold)).foregroundStyle(UI.accent)
                .frame(width: 80, height: 80).background(Circle().fill(UI.accent.opacity(0.12)))
            Text("No VPNs yet").font(.system(size: 18, weight: .semibold))
            Text("Set up installs the VPN apps you need and adds your first connection.\nTeammates can also send you a .vpnhub profile.")
                .font(.system(size: 12.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button { m.showSetup = true } label: { Label("Set up VPN Hub", systemImage: "wand.and.stars") }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Button { m.adding = true } label: { Label("Add connection", systemImage: "plus") }
                    .controlSize(.large)
                Button { if let id = Profiles.importFiles().first { m.focus = id } } label: { Label("Import profile…", systemImage: "square.and.arrow.down") }
                    .controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(UI.canvas)
    }
}
