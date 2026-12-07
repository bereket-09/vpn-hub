// Menu bar, Settings, details editor, quick switcher (⌘K) and connection history.
import SwiftUI
import AppKit

// MARK: - Menu bar

struct MenuBarLabel: View {
    @ObservedObject var m: Model
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        let n = m.connected.count
        let busy = vpns.contains { m.phase($0.id).busy || m.phase($0.id) == .input }
        HStack(spacing: 3) {
            Image(systemName: busy ? "shield.lefthalf.filled" : n > 0 ? "checkmark.shield.fill" : "shield")
            if n > 1 { Text("\(n)") }
        }
        .onAppear { m.openMain = { openWindow(id: "main") } }
    }
}

struct MenuContent: View {
    @ObservedObject var m: Model
    @ObservedObject var store = Store.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            LocationCard(m: m, live: m.live).padding(.top, 6)
            ForEach(Groups.ordered(store.vpns), id: \.self) { g in
                let list = store.vpns.filter { $0.group == g }
                if !list.isEmpty {
                    Text(Groups.title(g)).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 2)
                    ForEach(list) { v in MenuRow(v: v, m: m, job: m.job(v.id), live: m.live) }
                }
            }
            Rectangle().fill(UI.hairline).frame(height: 1).padding(.top, 8)
            HStack(spacing: 8) {
                Button { m.show() } label: { Label("Open VPN Hub", systemImage: "macwindow") }
                Spacer()
                if !m.connected.isEmpty {
                    Button { m.disconnectAll() } label: { Label("Disconnect all", systemImage: "power") }
                }
                Menu {
                    SettingsLink { Text("Settings…") }
                    Button("Quit VPN Hub") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .buttonStyle(.borderless).font(.system(size: 12))
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(width: 330)
        .tint(UI.accent)
        .onAppear { m.openMain = { openWindow(id: "main") } }
    }
}

struct MenuRow: View {
    let v: VPN
    @ObservedObject var m: Model
    @ObservedObject var job: Job
    @ObservedObject var live: Live
    @State private var hover = false
    var body: some View {
        let p = m.phase(v.id)
        HStack(spacing: 10) {
            Tile(v: v, size: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text(v.name).font(.system(size: 12.5, weight: .medium))
                Text(sub(p)).font(.system(size: 10.5)).foregroundStyle(p == .input ? UI.warn : .secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Button { m.toggle(v); if v.isInteractive && p != .on { m.show(v.id) } } label: {
                Group {
                    if p.busy { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "power").font(.system(size: 11, weight: .bold)) }
                }
                .frame(width: 26, height: 26)
                .background(Circle().fill(p == .on ? UI.good : Color.primary.opacity(hover ? 0.12 : 0.07)))
                .foregroundStyle(p == .on ? .white : .primary)
            }
            .buttonStyle(Pressable())
            .help(p == .on ? "Disconnect" : p.busy ? "Cancel" : "Connect")
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
        .background(hover ? UI.hover : .clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { m.show(v.id) }
    }
    func sub(_ p: Phase) -> String {
        switch p {
        case .on:
            if let ms = live.latency[v.id], ms >= 0 { return "Connected · \(ms) ms" }
            return "Connected"
        case .off: return v.client
        default: return p.label
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @AppStorage(Pref.notifyConnect) private var notifyConnect = true
    @AppStorage(Pref.notifyDrop) private var notifyDrop = true
    @AppStorage(Pref.notifyInput) private var notifyInput = true
    @AppStorage(Pref.startHidden) private var startHidden = true
    @AppStorage(Pref.showDock) private var showDock = true
    @AppStorage(Pref.rememberAnswers) private var remember = true
    @State private var atLogin = LoginItem.enabled
    @ObservedObject var store = Store.shared

    var body: some View {
        Form {
            Section("Start") {
                Toggle("Open VPN Hub when you log in", isOn: $atLogin)
                    .onChange(of: atLogin) { _, v in LoginItem.set(v) }
                Toggle("Start in the menu bar only (no window)", isOn: $startHidden).disabled(!atLogin)
                Toggle("Show in the Dock while the window is closed", isOn: $showDock)
            }
            Section("Setup") {
                HStack {
                    Button("Set up VPN Hub…") { Model.shared.show(); Model.shared.showSetup = true }
                    Button("Add connection…") { Model.shared.show(); Model.shared.adding = true }
                    Button("Import profile…") { Profiles.importFiles() }
                }
            }
            Section("Notify me when") {
                Toggle("a VPN connects (while VPN Hub is in the background)", isOn: $notifyConnect)
                Toggle("a VPN drops or disconnects on its own", isOn: $notifyDrop)
                Toggle("a VPN needs a username, password or code", isOn: $notifyInput)
            }
            Section {
                Toggle("Remember usernames I type (never passwords or codes)", isOn: $remember)
                Button("Forget remembered answers") {
                    for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("answer.") {
                        UserDefaults.standard.removeObject(forKey: k)
                    }
                }
            } header: { Text("Prompts") }
            Section {
                LabeledContent("Details file") {
                    Text(Paths.data.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Paths.data]) }
                    Button("Open in Text Editor") { NSWorkspace.shared.open(Paths.data) }
                    Button("Reload") { store.load() }
                }
                if let e = store.loadError { Text(e).foregroundStyle(UI.bad).font(.system(size: 11)) }
            } header: { Text("Data") } footer: {
                Text(Engine.hasLegacy
                     ? "Edit a VPN's details with ⌘E. VPNs without a Connection section use ~/.local/bin/vpn; the rest use VPN Hub's built-in engine."
                     : "Edit a VPN's details with ⌘E. Add connections with + in the sidebar (⌘N).")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 560)
        .tint(UI.accent)
    }
}

// MARK: - Details editor

struct KVEditor: View {
    let title: String
    @Binding var items: [Detail]
    var body: some View {
        Section {
            ForEach(items.indices, id: \.self) { i in
                HStack(spacing: 8) {
                    TextField("Label", text: Binding(get: { items[i].k }, set: { items[i].k = $0 }))
                        .frame(width: 170)
                    TextField("Value", text: Binding(get: { items[i].v }, set: { items[i].v = $0 }))
                        .font(.system(size: 12, design: .monospaced))
                    Button { items.remove(at: i) } label: { Image(systemName: "minus.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            Button { items.append(Detail(k: "", v: "")) } label: { Label("Add row", systemImage: "plus") }
                .buttonStyle(.borderless)
        } header: { Text(title) }
    }
}

struct LinesEditor: View {
    let title: String
    let hint: String
    @Binding var lines: [String]
    var body: some View {
        Section {
            TextEditor(text: Binding(get: { lines.joined(separator: "\n") },
                                     set: { lines = $0.components(separatedBy: "\n") }))
                .font(.system(size: 12.5)).frame(minHeight: 90)
                .scrollContentBackground(.hidden)
        } header: { Text(title) } footer: { Text(hint).font(.system(size: 11)).foregroundStyle(.secondary) }
    }
}

struct VPNEditor: View {
    @State var d: VPN
    let onDone: (VPN?) -> Void
    @State private var hasSite: Bool
    @State private var hasProbe: Bool
    @State private var confirmRemove = false

    init(v: VPN, onDone: @escaping (VPN?) -> Void) {
        _d = State(initialValue: v)
        _hasSite = State(initialValue: v.site != nil)
        _hasProbe = State(initialValue: v.probe != nil)
        self.onDone = onDone
    }

    func flag(_ kp: WritableKeyPath<VPN, Bool?>) -> Binding<Bool> {
        Binding(get: { d[keyPath: kp] ?? false }, set: { d[keyPath: kp] = $0 })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Tile(v: d, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Edit \(d.name)").font(.system(size: 15, weight: .semibold))
                    Text("Saved to vpns.json. Passwords never go here — say where they're pinned.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(16)
            Divider()
            Form {
                Section("Basics") {
                    TextField("Name", text: $d.name)
                    TextField("Client", text: $d.client)
                    GroupField(group: $d.group)
                    HStack {
                        TextField("Icon (SF Symbol)", text: $d.symbol)
                        Image(systemName: d.symbol).foregroundStyle(d.colors[0])
                    }
                    ColorPicker("Colour", selection: Binding(get: { d.colors[0] }, set: { d.tint = [hexString($0)] }),
                                supportsOpacity: false)
                }
                if let t = Templates.get(d.engineType) {
                    Section {
                        ConnectionFields(t: t, values: Binding(get: { d.connect ?? ["type": t.id] },
                                                               set: { var c = $0; c["type"] = t.id; d.connect = c }))
                    } header: { Text("Connection · \(t.name)") } footer: {
                        Text("Used by VPN Hub's engine to connect. Passwords are asked for when you connect, never stored.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Section("Behaviour") {
                    Toggle("Asks for usernames, passwords or codes", isOn: flag(\.interactive))
                    Toggle("Can't run alongside any other VPN", isOn: flag(\.exclusive))
                    Toggle("Full tunnel (all traffic goes through it)", isOn: flag(\.fullTunnel))
                    Toggle("Split tunnel (only the customer's networks)", isOn: flag(\.splitTunnel))
                    Toggle("Reconnect automatically if it drops", isOn: flag(\.autoReconnect))
                        .disabled(d.isInteractive)
                }
                LinesEditor(title: "How to connect", hint: "One step per line.", lines: $d.steps)
                KVEditor(title: "Access", items: $d.access)
                KVEditor(title: "Servers & tools", items: $d.servers)
                KVEditor(title: "People", items: $d.people)
                Section {
                    ForEach(d.links.indices, id: \.self) { i in
                        HStack(spacing: 8) {
                            TextField("Title", text: $d.links[i].title).frame(width: 200)
                            TextField("URL", text: $d.links[i].url).font(.system(size: 12, design: .monospaced))
                            Button { d.links.remove(at: i) } label: { Image(systemName: "minus.circle.fill") }
                                .buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                    Button { d.links.append(Link(title: "", url: "https://", icon: "link")) } label: { Label("Add link", systemImage: "plus") }
                        .buttonStyle(.borderless)
                } header: { Text("Links") }
                LinesEditor(title: "Good to know", hint: "One tip per line.", lines: $d.tips)
                Section {
                    Toggle("Show the customer's location on the map", isOn: $hasSite)
                    if hasSite {
                        TextField("Place", text: Binding(get: { d.site?.name ?? "" }, set: { d.site = SiteInfo(name: $0, lat: d.site?.lat ?? 0, lon: d.site?.lon ?? 0) }))
                        HStack {
                            TextField("Latitude", value: Binding(get: { d.site?.lat ?? 0 }, set: { d.site?.lat = $0 }), format: .number)
                            TextField("Longitude", value: Binding(get: { d.site?.lon ?? 0 }, set: { d.site?.lon = $0 }), format: .number)
                        }
                    }
                } header: { Text("Map") } footer: { Text("Tip: right-click a place in Apple Maps → Copy Coordinates.").font(.system(size: 11)).foregroundStyle(.secondary) }
                Section {
                    Toggle("Measure latency", isOn: $hasProbe)
                    if hasProbe {
                        TextField("Host", text: Binding(get: { d.probe?.host ?? "" }, set: { d.probe = ProbeInfo(host: $0, port: d.probe?.port ?? 22, label: d.probe?.label ?? "") }))
                        TextField("TCP port (0 = ping)", value: Binding(get: { d.probe?.port ?? 22 }, set: { d.probe?.port = $0 }), format: .number)
                        TextField("Label", text: Binding(get: { d.probe?.label ?? "" }, set: { d.probe?.label = $0 }))
                    }
                } header: { Text("Latency") }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Menu {
                    Button("Export profile…") { Profiles.export(d) }
                    Divider()
                    Button("Remove \(d.name)…", role: .destructive) { confirmRemove = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Spacer()
                Button("Save") {
                    var out = d
                    if !hasSite { out.site = nil } else if out.site == nil { out.site = SiteInfo(name: "", lat: 0, lon: 0) }
                    if !hasProbe { out.probe = nil }
                    out.steps = out.steps.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    out.tips = out.tips.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    out.access.removeAll { $0.k.isEmpty && $0.v.isEmpty }
                    out.servers.removeAll { $0.k.isEmpty && $0.v.isEmpty }
                    out.people.removeAll { $0.k.isEmpty && $0.v.isEmpty }
                    out.links.removeAll { $0.title.isEmpty || $0.url == "https://" }
                    onDone(out)
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }.padding(14)
        }
        .frame(width: 640, height: 720)
        .tint(UI.accent)
        .confirmationDialog("Remove \(d.name) from VPN Hub?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) {
                if Model.shared.isOn(d.id) { Model.shared.disconnect(d) }
                Store.shared.remove(d.id); Model.shared.flash("Removed \(d.name)"); onDone(nil)
            }
        } message: { Text("Only its details in VPN Hub are removed; the VPN app stays installed. A backup is kept in vpns.backup.json.") }
    }
}

func hexString(_ c: Color) -> String {
    guard let n = NSColor(c).usingColorSpace(.sRGB) else { return "#6D4AFF" }
    return String(format: "#%02X%02X%02X", Int(round(n.redComponent * 255)), Int(round(n.greenComponent * 255)), Int(round(n.blueComponent * 255)))
}

// MARK: - Quick switcher (⌘K)

struct SwitchItem: Identifiable {
    enum Kind { case vpn, server, person, link }
    let id = UUID()
    let kind: Kind
    let vpn: VPN
    let title: String
    let sub: String
    let value: String
}

struct Switcher: View {
    @ObservedObject var m: Model
    let select: (String, Tab?) -> Void
    @State private var q = ""
    @State private var idx = 0
    @FocusState private var focused: Bool

    var results: [SwitchItem] {
        var out: [SwitchItem] = []
        let t = q.lowercased().trimmingCharacters(in: .whitespaces)
        func hit(_ s: String) -> Bool { t.isEmpty || s.lowercased().contains(t) }
        for v in vpns where hit(v.name + " " + v.client + " " + v.id) {
            out.append(SwitchItem(kind: .vpn, vpn: v, title: v.name, sub: "\(v.client) · \(m.phase(v.id).label)", value: v.id))
        }
        guard !t.isEmpty else { return out }
        for v in vpns {
            for d in v.servers + v.access where hit(d.k + " " + d.v) {
                out.append(SwitchItem(kind: .server, vpn: v, title: d.k, sub: "\(v.name) · \(Val(d.v).main)", value: Val(d.v).main))
            }
            for d in v.people where hit(d.k + " " + d.v) {
                out.append(SwitchItem(kind: .person, vpn: v, title: d.v, sub: "\(v.name) · \(d.k)", value: d.v))
            }
            for l in v.links where hit(l.title) {
                out.append(SwitchItem(kind: .link, vpn: v, title: l.title, sub: v.name, value: l.url))
            }
        }
        return Array(out.prefix(40))
    }

    var body: some View {
        let r = results
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Jump to a VPN, server, IP, person or link…", text: $q)
                    .textFieldStyle(.plain).font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { if r.indices.contains(idx) { run(r[idx]) } }
                    .onKeyPress(.downArrow) { idx = min(idx + 1, max(r.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { idx = max(idx - 1, 0); return .handled }
                    .onKeyPress(.escape) { m.showSwitcher = false; return .handled }
            }
            .padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(r.enumerated()), id: \.element.id) { i, it in
                            HStack(spacing: 10) {
                                if it.kind == .vpn { Tile(v: it.vpn, size: 24) }
                                else {
                                    Image(systemName: it.kind == .server ? "server.rack" : it.kind == .person ? "person.fill" : "link")
                                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(UI.accent)
                                        .frame(width: 24, height: 24)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(UI.accent.opacity(0.12)))
                                }
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(it.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    Text(it.sub).font(.system(size: 11, design: it.kind == .server ? .monospaced : .default))
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if i == idx {
                                    Text(it.kind == .vpn ? "Open ↩" : it.kind == .link ? "Open link ↩" : "Copy ↩")
                                        .font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8).fill(i == idx ? UI.accent.opacity(0.12) : .clear))
                            .contentShape(Rectangle())
                            .onTapGesture { run(it) }
                            .id(i)
                        }
                        if r.isEmpty {
                            Text("Nothing matches “\(q)”").foregroundStyle(.secondary).padding(30)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: idx) { _, i in proxy.scrollTo(i) }
            }
            .frame(height: 340)
        }
        .frame(width: 560)
        .onAppear { focused = true }
        .onChange(of: q) { _, _ in idx = 0 }
        .tint(UI.accent)
    }

    func run(_ it: SwitchItem) {
        m.showSwitcher = false
        switch it.kind {
        case .vpn: select(it.vpn.id, nil)
        case .server: copy(it.value); select(it.vpn.id, .servers); m.flash("Copied \(it.value)")
        case .person: select(it.vpn.id, .contacts)
        case .link: if let u = URL(string: it.value) { NSWorkspace.shared.open(u) }
        }
    }
}

// MARK: - History

struct HistoryList: View {
    let v: VPN
    @ObservedObject var history = History.shared
    var body: some View {
        let list = history.last(v.id)
        Panel(title: "Recent connections", trailing: list.isEmpty ? nil : "Last \(list.count)") {
            if list.isEmpty {
                Text("Nothing yet. Connections, drops and failed attempts show up here.")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary).padding(16)
            }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, e in
                if i > 0 { RowDivider(inset: 46) }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: icon(e.result)).font(.system(size: 11, weight: .bold)).foregroundStyle(color(e.result))
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(label(e.result)).font(.system(size: 13, weight: .medium))
                            if let d = e.duration, e.result == .connected || e.result == .dropped {
                                Text(dur(d)).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                            }
                        }
                        if !e.note.isEmpty { Text(e.note).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    Spacer()
                    Text(e.start.formatted(.relative(presentation: .named))).font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .help(e.start.formatted(date: .abbreviated, time: .shortened))
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
        }
    }
    func icon(_ r: HistoryEntry.Result) -> String {
        switch r { case .connected: "checkmark.circle.fill"; case .dropped: "bolt.slash.fill"; case .failed: "xmark.circle.fill"; case .cancelled: "minus.circle.fill" }
    }
    func color(_ r: HistoryEntry.Result) -> Color {
        switch r { case .connected: UI.good; case .dropped: UI.warn; case .failed: UI.bad; case .cancelled: .secondary }
    }
    func label(_ r: HistoryEntry.Result) -> String {
        switch r { case .connected: "Session"; case .dropped: "Dropped"; case .failed: "Couldn't connect"; case .cancelled: "Cancelled" }
    }
    func dur(_ s: TimeInterval) -> String {
        let m = Int(s) / 60
        return m < 60 ? "\(max(m, 0))m" : "\(m / 60)h \(m % 60)m"
    }
}

// MARK: - Toast

struct Toast: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(UI.hairline))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }
}
