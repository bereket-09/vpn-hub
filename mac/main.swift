// VPN Hub — one window for all your VPNs.
// Wraps ~/.local/bin/vpn (status / up / down). Everything runs inside the app:
// prompts (username, Mac password, VPN password, token) are answered inline.
// Build: ./build.sh
import SwiftUI
import AppKit

// MARK: - Shell

/// Runs a bash script (args[0]) with its arguments and returns stdout.
func shell(_ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    p.environment = env
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: d, encoding: .utf8) ?? ""
}

func copy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: - Design tokens (calm, one accent — same family as TermDeck / Tsehafi)

enum UI {
    static let accent = Color(red: 0.427, green: 0.290, blue: 1.0)          // violet
    static let good = Color(red: 0.11, green: 0.72, blue: 0.47)
    static let warn = Color(red: 0.96, green: 0.62, blue: 0.13)
    static let bad = Color(red: 0.93, green: 0.30, blue: 0.33)

    private static func dyn(_ dark: CGFloat, _ light: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            NSColor(white: a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light, alpha: 1)
        })
    }
    static let canvas = dyn(0.075, 0.962)
    static let raised = dyn(0.115, 1.0)
    static let sunken = dyn(0.055, 0.945)
    static let hairline = Color.primary.opacity(0.08)
    static let hover = Color.primary.opacity(0.05)
}

// MARK: - Value parsing: show the useful bit, copy only the useful bit

struct Val {
    var main: String
    var note: String?
    var port: String?
    var parts: [String] = []
    var mono: Bool { Val.technical(main) }
    var url: URL? { (main.hasPrefix("http") || main.hasPrefix("slack://")) ? URL(string: main) : nil }

    static func technical(_ s: String) -> Bool {
        guard !s.isEmpty, s.rangeOfCharacter(from: .whitespaces) == nil else { return false }
        if s.rangeOfCharacter(from: CharacterSet(charactersIn: ".@:/_0123456789-")) != nil { return true }
        return s.first?.isLowercase ?? false
    }

    init(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespaces)
        var notes: [String] = []
        if let r = s.range(of: #"\s*\(([^)]*)\)\s*$"#, options: .regularExpression) {
            notes.append(String(s[r]).trimmingCharacters(in: CharacterSet(charactersIn: " ()")))
            s = String(s[..<r.lowerBound])
        }
        if let r = s.range(of: " — ") {
            notes.insert(String(s[r.upperBound...]), at: 0)
            s = String(s[..<r.lowerBound])
        }
        if let r = s.range(of: #"^\S+\s+port\s+\d+"#, options: .regularExpression), r.lowerBound == s.startIndex {
            let bits = s[r].split(separator: " ", omittingEmptySubsequences: true)
            let rest = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
            main = String(bits[0]); port = String(bits.last!)
            if !rest.isEmpty { notes.insert(rest, at: 0) }
        } else {
            main = s
        }
        let pieces = main.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if pieces.count > 1, pieces.allSatisfy({ Val.technical($0) }) { parts = pieces }
        note = notes.isEmpty ? nil : notes.joined(separator: " · ")
    }

    var sshCommand: String? { port.map { "ssh -p \($0) \(main)" } }
}

// MARK: - Small pieces

struct Tile: View {
    let v: VPN; var size: CGFloat = 32
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(v.colors[0].opacity(0.16))
            .overlay(Image(systemName: v.symbol).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(v.colors[0]))
            .frame(width: size, height: size)
    }
}

struct Chip: View {
    let phase: Phase
    var body: some View {
        HStack(spacing: 6) {
            if phase.busy { ProgressView().controlSize(.mini) }
            else { Circle().fill(phase.color).frame(width: 6, height: 6) }
            Text(phase.label).font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(phase == .off ? Color.primary.opacity(0.06) : phase.color.opacity(0.13)))
        .foregroundStyle(phase == .off ? Color.secondary : phase.color)
    }
}

struct Panel<C: View>: View {
    var title: String? = nil
    var trailing: String? = nil
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || trailing != nil {
                HStack {
                    if let title { Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary) }
                    Spacer()
                    if let trailing { Text(trailing).font(.system(size: 11)).foregroundStyle(.tertiary) }
                }.padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(UI.raised))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(UI.hairline))
        }
    }
}

struct RowDivider: View {
    var inset: CGFloat = 16
    var body: some View { Rectangle().fill(UI.hairline).frame(height: 1).padding(.leading, inset) }
}

struct CopyChip: View {
    let text: String
    var sshVPN: String? = nil
    @State private var hover = false
    @State private var done = false
    var body: some View {
        Button {
            if text.hasPrefix("http"), let u = URL(string: text) { NSWorkspace.shared.open(u) }
            else { copy(text); flash() }
        } label: {
            HStack(spacing: 5) {
                Text(text).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                Image(systemName: done ? "checkmark" : text.hasPrefix("http") ? "arrow.up.forward" : "doc.on.doc")
                    .font(.system(size: 9, weight: .semibold)).opacity(hover || done ? 1 : 0.35)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hover ? 0.09 : 0.05)))
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .contextMenu {
            Button("Copy") { copy(text) }
            if Val.technical(text), !text.contains("."), !text.contains("/"), let id = sshVPN {
                Button("Open “ssh \(text)” in TermDeck") { TermDeckLink.open(SSHTarget(host: text), vpn: id) }
            }
        }
        .help(text.hasPrefix("http") ? "Open" : "Copy")
    }
    func flash() { done = true; DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { done = false } }
}

struct InfoRow: View {
    let d: Detail
    var vpn: VPN? = nil
    var online = false
    @State private var hover = false
    @State private var copied = false
    var body: some View {
        let val = Val(d.v)
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(d.k).font(.system(size: 12.5)).foregroundStyle(.secondary)
                .frame(width: 168, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                if !val.parts.isEmpty {
                    FlowChips(items: val.parts, sshVPN: d.k.lowercased().contains("ssh") ? vpn?.id : nil)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(val.main)
                            .font(.system(size: 13, weight: val.mono ? .medium : .regular, design: val.mono ? .monospaced : .default))
                            .foregroundStyle(val.url != nil ? UI.accent : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let port = val.port {
                            Text("port \(port)").font(.system(size: 11, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.primary.opacity(0.06))).foregroundStyle(.secondary)
                        }
                    }
                }
                if let n = val.note {
                    Text(n).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if online, let e = endpoint(d) { HealthDot(e: e, health: Model.shared.health) }
            if let vpn, let t = sshTarget(d) {
                Button { TermDeckLink.open(t, vpn: vpn.id) } label: {
                    Label("SSH", systemImage: "terminal").font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(UI.accent.opacity(0.12))).foregroundStyle(UI.accent)
                }
                .buttonStyle(Pressable())
                .opacity(hover ? 1 : 0)
                .help("Open \(t.command) in TermDeck")
            }
            if val.parts.isEmpty {
                Group {
                    if copied { Label("Copied", systemImage: "checkmark").foregroundStyle(UI.good) }
                    else if val.url != nil { Image(systemName: "arrow.up.forward").foregroundStyle(.secondary) }
                    else { Image(systemName: "doc.on.doc").foregroundStyle(.secondary) }
                }
                .font(.system(size: 11, weight: .medium)).labelStyle(.titleAndIcon)
                .opacity(hover || copied ? 1 : 0)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(hover && val.parts.isEmpty ? UI.hover : .clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            guard val.parts.isEmpty else { return }
            if let u = val.url { NSWorkspace.shared.open(u) }
            else {
                copy(val.main); copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            }
        }
        .contextMenu {
            Button("Copy \(val.mono ? "value" : "text")") { copy(val.main) }
            if let ssh = val.sshCommand { Button("Copy “\(ssh)”") { copy(ssh) } }
            if let vpn, let t = sshTarget(d) { Button("Open in TermDeck") { TermDeckLink.open(t, vpn: vpn.id) } }
            if val.note != nil { Button("Copy with note") { copy(d.v) } }
            if let u = val.url { Button("Open") { NSWorkspace.shared.open(u) } }
        }
        .help(val.url != nil ? "Click to open" : "Click to copy")
    }
}

struct FlowChips: View {
    let items: [String]
    var sshVPN: String? = nil
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { ForEach(items, id: \.self) { CopyChip(text: $0, sshVPN: sshVPN) } }
            VStack(alignment: .leading, spacing: 6) { ForEach(items, id: \.self) { CopyChip(text: $0, sshVPN: sshVPN) } }
        }
    }
}

struct InfoList: View {
    let items: [Detail]
    var vpn: VPN? = nil
    var online = false
    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { i, d in
            if i > 0 { RowDivider() }
            InfoRow(d: d, vpn: vpn, online: online)
        }
    }
}

struct LinkRow: View {
    let l: Link
    @State private var hover = false
    var body: some View {
        Button { if let u = URL(string: l.url) { NSWorkspace.shared.open(u) } } label: {
            HStack(spacing: 12) {
                Image(systemName: l.icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(UI.accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(UI.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(l.title).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(1)
                    Text(kind).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.forward").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .opacity(hover ? 1 : 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(hover ? UI.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .contextMenu { Button("Copy link") { copy(l.url) } }
    }
    var kind: String {
        if l.url.hasPrefix("slack://") { return "Slack channel" }
        if l.url.contains("atlassian.net") { return "Jira" }
        if (l.url.contains("/books/") || l.url.contains("/shelves/")) { return "BookStack" }
        return URL(string: l.url)?.host ?? l.url
    }
}

// MARK: - Connection hero

struct Pressable: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.scaleEffect(c.isPressed ? 0.96 : 1).animation(.snappy(duration: 0.15), value: c.isPressed)
    }
}

struct Shield: View {
    let phase: Phase
    @State private var spin = false
    @State private var breathe = false
    @ObservedObject private var vis = Model.shared.visibleFlag
    var color: Color { phase == .on ? UI.good : phase.busy ? UI.accent : phase == .input || phase == .setup ? UI.warn : .secondary }
    var body: some View {
        ZStack {
            Circle().fill(color.opacity(phase == .off ? 0.07 : 0.12))
            if phase == .on {
                Circle().strokeBorder(UI.good.opacity(0.35), lineWidth: 1.5)
            }
            if phase.busy {
                Circle().trim(from: 0, to: 0.28)
                    .stroke(UI.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(spin ? .linear(duration: 1).repeatForever(autoreverses: false) : nil, value: spin)
                    .onAppear { spin = vis.value }.onDisappear { spin = false }
                    .onChange(of: vis.value) { _, v in spin = v }
            }
            Image(systemName: icon).font(.system(size: 30, weight: .medium)).foregroundStyle(color)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: phase == .on)
        }
        .frame(width: 76, height: 76)
        .background(Circle().fill(UI.raised))
        .scaleEffect(breathe && phase == .on ? 1.04 : 1)
        .animation(phase == .on && breathe ? .easeInOut(duration: 2.2).repeatForever(autoreverses: true) : .default, value: breathe)
        .onAppear { breathe = vis.value }
        .onChange(of: vis.value) { _, v in breathe = v }
    }
    var icon: String {
        switch phase {
        case .on: "checkmark.shield.fill"
        case .input: "key.fill"
        case .setup: "wrench.and.screwdriver"
        case .waiting: "hourglass"
        case .connecting, .disconnecting: "shield"
        case .off: "shield.slash"
        }
    }
}

struct PowerButton: View {
    let phase: Phase; let action: () -> Void
    @State private var hover = false
    var body: some View {
        let on = phase == .on
        let busy = phase.busy || phase == .input
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: busy ? "xmark" : "power").font(.system(size: 12, weight: .bold))
                Text(busy ? "Cancel" : on ? "Disconnect" : "Connect").font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(on || busy ? Color.primary : .white)
            .frame(minWidth: 170).frame(height: 38).padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(on || busy ? AnyShapeStyle(Color.primary.opacity(hover ? 0.11 : 0.07)) : AnyShapeStyle(UI.accent.opacity(hover ? 0.88 : 1)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
        .onHover { hover = $0 }
        .keyboardShortcut(.return, modifiers: .command)
        .animation(.snappy, value: phase)
    }
}

struct Hero: View {
    let v: VPN
    @ObservedObject var m: Model
    @ObservedObject var job: Job
    @ObservedObject var live: Live
    var body: some View {
        let phase = m.phase(v.id)
        let clash = m.conflicts(for: v)
        VStack(alignment: .leading, spacing: 0) {
            RouteMap(v: v, phase: phase, live: live)
                .frame(height: 260)
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [UI.raised.opacity(0), UI.raised], startPoint: .top, endPoint: .bottom)
                        .frame(height: 80).allowsHitTesting(false)
                }
            HStack(alignment: .center, spacing: 22) {
                Shield(phase: phase)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title(phase)).font(.system(size: 22, weight: .bold))
                        .contentTransition(.interpolate)
                    Text(subtitle(phase)).font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).lineLimit(3)
                }
                Spacer(minLength: 12)
                PowerButton(phase: phase) {
                    if phase.busy || phase == .input { m.cancel(v) }
                    else if phase == .on { m.disconnect(v) }
                    else if clash.isEmpty { m.connect(v) }
                    else { m.connectAfterClearing(v) }
                }
            }
            .padding(.horizontal, 22).padding(.bottom, 22).padding(.top, -34)

            if !clash.isEmpty && phase != .on && !phase.busy {
                RowDivider(inset: 0)
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(UI.warn)
                    Text("\(v.name) can't run alongside \(clash.map(\.name).joined(separator: ", ")). Connect turns \(clash.count == 1 ? "it" : "them") off first.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Connect anyway") { m.connect(v) }.buttonStyle(.link).font(.system(size: 12))
                }
                .padding(.horizontal, 22).padding(.vertical, 11)
                .background(UI.warn.opacity(0.06))
            }

            ForEach(m.clashes(for: v.id), id: \.self) { c in
                let other = Store.shared.vpn(c.a == v.id ? c.b : c.a)?.name ?? "another VPN"
                RowDivider(inset: 0)
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(UI.warn)
                    Text("\(v.name) and \(other) both route \(c.net). Servers in that range may go through the wrong tunnel.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 22).padding(.vertical, 11)
                .background(UI.warn.opacity(0.06))
            }

            if phase == .on {
                RowDivider(inset: 0)
                LiveStrip(v: v, live: live).padding(18)
            }
        }
        .background(
            ZStack {
                UI.raised
                if phase == .on {
                    LinearGradient(colors: [UI.good.opacity(0.07), .clear], startPoint: .top, endPoint: .center)
                }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(phase == .on ? UI.good.opacity(0.25) : UI.hairline))
        .animation(.easeInOut(duration: 0.25), value: phase)
    }

    func title(_ p: Phase) -> String {
        switch p {
        case .on: "Connected"
        case .off: "Not connected"
        case .setup: "Setup needed"
        case .waiting: "Awaiting approval"
        case .connecting: "Connecting…"
        case .disconnecting: "Disconnecting…"
        case .input: "Waiting for you"
        }
    }

    func subtitle(_ p: Phase) -> String {
        if p == .input, let pr = job.prompt { return "Answer below: \(pr.text.trimmingCharacters(in: CharacterSet(charactersIn: ": ")))" }
        if p == .on, let t = live.tunnels[v.id] { return "\(v.client) · tunnel \(t.ip)" }
        let s = m.status[v.id] ?? "Checking…"
        if s.lowercased().hasPrefix("disconnected") || s.lowercased().hasPrefix("connected") || p.busy { return v.client }
        return s
    }
}

// MARK: - Activity (replaces the Terminal window)

struct ActivityPanel: View {
    let v: VPN
    @ObservedObject var job: Job
    @State private var answer = ""
    @State private var expanded = true
    @State private var copied = false
    @FocusState private var focused: Bool

    static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    var needsAccessibility: Bool { job.lines.suffix(12).contains { $0.text.contains("Couldn't drive GlobalProtect") } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() } } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(expanded ? 90 : 0)).foregroundStyle(.tertiary)
                        Text("Activity").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if job.running {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(job.prompt != nil ? "waiting for you" : "running").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else if !expanded, let last = job.lines.last(where: { !$0.text.isEmpty }) {
                    Text(last.text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { copy(job.text); copied = true; DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { copied = false } } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }.help("Copy log")
                if !job.running {
                    Button { job.clear() } label: { Image(systemName: "trash") }.help("Clear")
                }
            }
            .buttonStyle(.borderless).font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.vertical, 10)

            if expanded {
                RowDivider(inset: 0)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(job.lines) { l in LogRow(l: l).id(l.id) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: min(240, max(60, CGFloat(job.lines.count) * 19 + 22)))
                    .background(UI.sunken.opacity(0.5))
                    .onAppear { if let l = job.lines.last { proxy.scrollTo(l.id, anchor: .bottom) } }
                    .onChange(of: job.lines.count) { _, _ in
                        if let l = job.lines.last { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(l.id, anchor: .bottom) } }
                    }
                }
            }

            if needsAccessibility && !job.running {
                RowDivider(inset: 0)
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(UI.warn)
                    Text("Allow VPN Hub under Accessibility so it can click through GlobalProtect for you.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }.controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }

            if let p = job.prompt {
                RowDivider(inset: 0)
                promptBar(p)
            }
        }
        .background(UI.raised)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(job.prompt != nil ? UI.accent.opacity(0.45) : UI.hairline, lineWidth: job.prompt != nil ? 1.5 : 1))
        .onAppear { if job.prompt != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focused = true } } }
        .onChange(of: job.prompt) { _, p in
            answer = p.flatMap { job.remembered($0) } ?? ""
            if p != nil { expanded = true; DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { focused = true } }
        }
    }

    @ViewBuilder func promptBar(_ p: Prompt) -> some View {
        let label = p.text.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: p.secret ? "lock.fill" : p.enterOnly ? "arrow.turn.down.left" : "text.cursor")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(UI.accent)
                Text(label).font(.system(size: 12, weight: .semibold))
            }
            if p.enterOnly {
                HStack {
                    Text("Finish the step in your browser, then continue.").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Continue") { job.answer("") }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            } else {
                HStack(spacing: 8) {
                    Group {
                        if p.secret { SecureField(hint(p), text: $answer) }
                        else { TextField(hint(p), text: $answer) }
                    }
                    .textFieldStyle(.plain).font(.system(size: 13, design: p.secret ? .default : .monospaced))
                    .focused($focused)
                    .onSubmit { send() }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(UI.sunken))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(focused ? UI.accent.opacity(0.6) : UI.hairline))
                    Button("Send") { send() }.buttonStyle(.borderedProminent)
                        .disabled(p.secret && answer.isEmpty)
                }
                if p.secret {
                    Text("Goes straight to the VPN program. VPN Hub never stores it.").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(14)
        .background(UI.accent.opacity(0.05))
    }

    func hint(_ p: Prompt) -> String {
        if let s = p.suggestion { return "\(s) — press Return to keep it" }
        let l = p.text.lowercased()
        if l.contains("password") && l.contains("mac") { return "Your Mac login password" }
        if l.contains("password") { return "Password" }
        if l.contains("token") || l.contains("code") { return "Code" }
        return "Type and press Return"
    }

    func send() { job.answer(answer); answer = "" }
}

struct LogRow: View {
    let l: LogLine
    var body: some View {
        if l.text.isEmpty { Color.clear.frame(height: 4) }
        else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(ActivityPanel.time.string(from: l.at))
                    .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                Image(systemName: icon).font(.system(size: l.kind == .out ? 4 : 9, weight: .bold)).foregroundStyle(color).frame(width: 10)
                Text(linked(l.text))
                    .font(.system(size: 12, weight: l.kind == .info || l.kind == .prompt ? .semibold : .regular,
                                  design: l.kind == .info ? .default : .monospaced))
                    .foregroundStyle(l.kind == .out ? Color.primary.opacity(0.8) : l.kind == .info ? Color.primary : color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    var icon: String {
        switch l.kind {
        case .out: "circle.fill"; case .prompt: "questionmark"; case .input: "arrow.right"
        case .info: "chevron.right"; case .ok: "checkmark"; case .warn: "exclamationmark"; case .err: "xmark"
        }
    }
    var color: Color {
        switch l.kind {
        case .out: Color.secondary.opacity(0.5); case .prompt, .input: UI.accent; case .info: UI.accent
        case .ok: UI.good; case .warn: UI.warn; case .err: UI.bad
        }
    }
    func linked(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in det.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                guard let u = m.url, let r = Range(m.range, in: s),
                      let lo = AttributedString.Index(r.lowerBound, within: a),
                      let hi = AttributedString.Index(r.upperBound, within: a) else { continue }
                a[lo..<hi].link = u
                a[lo..<hi].underlineStyle = .single
            }
        }
        return a
    }
}

// MARK: - Detail screen

enum Tab: String, CaseIterable, Identifiable {
    case guide = "Guide", access = "Access", servers = "Servers", contacts = "Contacts", history = "History"
    var id: String { rawValue }
}

struct SectionTabs: View {
    @Binding var sel: Tab
    let counts: [Tab: Int]
    @Namespace private var ns
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases) { s in
                Button { withAnimation(.easeInOut(duration: 0.18)) { sel = s } } label: {
                    HStack(spacing: 6) {
                        Text(s.rawValue).font(.system(size: 12.5, weight: sel == s ? .semibold : .regular))
                        if let c = counts[s], c > 0 {
                            Text("\(c)").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background {
                        if sel == s {
                            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(UI.raised)
                                .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "tab", in: ns)
                        }
                    }
                    .foregroundStyle(sel == s ? Color.primary : Color.secondary)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}

struct DetailScreen: View {
    let v: VPN
    @ObservedObject var m: Model
    @ObservedObject var job: Job
    @State private var tab: Tab = .guide

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                Hero(v: v, m: m, job: job, live: m.live)
                if !job.lines.isEmpty {
                    ActivityPanel(v: v, job: job)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                SectionTabs(sel: $tab, counts: [.access: v.access.count, .servers: v.servers.count,
                                                .contacts: v.links.count + v.people.count])
                    .padding(.top, 6)
                Group {
                    switch tab {
                    case .guide: guide
                    case .access: Panel(trailing: "Click to copy · right-click for more") { InfoList(items: v.access) }
                    case .servers: servers
                    case .contacts: contacts
                    case .history: HistoryList(v: v)
                    }
                }
                .id(tab)
                .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
            }
            .padding(.horizontal, 32).padding(.vertical, 24)
            .frame(maxWidth: 880)
            .onChange(of: m.requestedTab) { _, t in if let t { tab = t; m.requestedTab = nil } }
            .onAppear { if let t = m.requestedTab { tab = t; m.requestedTab = nil } }
            .animation(.snappy, value: job.lines.isEmpty)
            .animation(.easeInOut(duration: 0.2), value: tab)
            .frame(maxWidth: .infinity)
        }
        .background(UI.canvas)
    }

    var header: some View {
        HStack(spacing: 14) {
            Tile(v: v, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(v.name).font(.system(size: 20, weight: .bold))
                Text("\(v.client) · \(v.group)").font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            Spacer()
            Button { m.editing = v } label: { Image(systemName: "square.and.pencil") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Edit details (⌘E)")
            Chip(phase: m.phase(v.id))
        }
    }

    var servers: some View {
        let online = m.isOn(v.id)
        return VStack(alignment: .leading, spacing: 10) {
            Panel(trailing: online ? "Live checks every 30 s · hover a server for SSH" : "Connect to check which servers answer") {
                InfoList(items: v.servers, vpn: v, online: online)
            }
            if online {
                HStack {
                    Spacer()
                    Button { m.health.check(v, force: true) } label: { Label("Check now", systemImage: "arrow.clockwise") }
                        .buttonStyle(.borderless).font(.system(size: 11.5))
                }
            }
        }
        .onAppear { if online { m.health.check(v) } }
    }

    var guide: some View {
        VStack(alignment: .leading, spacing: 18) {
            Panel(title: "How to connect") {
                ForEach(Array(v.steps.enumerated()), id: \.offset) { i, s in
                    if i > 0 { RowDivider(inset: 52) }
                    HStack(alignment: .top, spacing: 14) {
                        Text("\(i + 1)").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundStyle(UI.accent)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(UI.accent.opacity(0.12)))
                        Text(s).font(.system(size: 13)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
            if !v.tips.isEmpty {
                Panel(title: "Good to know") {
                    ForEach(Array(v.tips.enumerated()), id: \.offset) { i, t in
                        if i > 0 { RowDivider(inset: 44) }
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Image(systemName: "lightbulb").font(.system(size: 12)).foregroundStyle(UI.warn).frame(width: 16)
                            Text(t).font(.system(size: 13)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 11)
                    }
                }
            }
        }
    }

    var contacts: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !v.links.isEmpty {
                Panel(title: "Links") {
                    ForEach(Array(v.links.enumerated()), id: \.offset) { i, l in
                        if i > 0 { RowDivider(inset: 52) }
                        LinkRow(l: l)
                    }
                }
            }
            if !v.people.isEmpty { Panel(title: "People") { InfoList(items: v.people) } }
        }
    }
}

// MARK: - Sidebar

struct SidebarRow: View {
    let v: VPN
    @ObservedObject var m: Model
    @ObservedObject var live: Live
    @ObservedObject var job: Job
    var body: some View {
        let phase = m.phase(v.id)
        HStack(spacing: 10) {
            Tile(v: v, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(v.name).font(.system(size: 13, weight: .medium))
                Text(sub(phase)).font(.system(size: 11)).foregroundStyle(phase == .input ? UI.warn : .secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if phase == .on, let ms = live.latency[v.id] {
                Text(ms < 0 ? "—" : "\(ms) ms").font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(latColor(ms))
            }
            if phase.busy { ProgressView().controlSize(.mini) }
            else if phase == .on {
                PulsePin(color: UI.good, size: 7).frame(width: 12, height: 12).scaleEffect(0.75)
            } else {
                Circle().fill(phase == .off ? Color.secondary.opacity(0.3) : phase.color).frame(width: 7, height: 7)
            }
        }
        .padding(.vertical, 4)
    }
    func sub(_ p: Phase) -> String {
        switch p {
        case .on: live.tunnels[v.id]?.ip ?? "Connected"
        case .input: "Needs your input"
        case .connecting, .disconnecting, .waiting, .setup: p.label
        case .off: v.client
        }
    }
}

struct ContentView: View {
    @ObservedObject var m = Model.shared
    @ObservedObject var store = Store.shared
    @AppStorage("selectedVPN") private var sel: String = "wg"
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { Optional(sel) }, set: { sel = $0 ?? sel })) {
                ForEach(Groups.ordered(store.vpns), id: \.self) { g in
                    Section(Groups.title(g)) {
                        ForEach(vpns.filter { $0.group == g }) { v in
                            SidebarRow(v: v, m: m, live: m.live, job: m.job(v.id)).tag(v.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 240, ideal: 260)
            .safeAreaInset(edge: .top) { LocationCard(m: m, live: m.live) }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 8) {
                    Menu {
                        Button { m.adding = true } label: { Label("Add connection…", systemImage: "plus") }
                        Button { if let id = Profiles.importFiles().first { sel = id } } label: { Label("Import profile…", systemImage: "square.and.arrow.down") }
                        Divider()
                        Button { m.showSetup = true } label: { Label("Set up VPN Hub…", systemImage: "wand.and.stars") }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Add a connection")
                    if !m.connected.isEmpty {
                        Button { m.disconnectAll() } label: {
                            Label("Disconnect all", systemImage: "power").font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity).padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else { Spacer() }
                }
                .padding(10)
            }
        } detail: {
            if let v = vpns.first(where: { $0.id == sel }) {
                DetailScreen(v: v, m: m, job: m.job(v.id)).id(v.id)
            } else if store.vpns.isEmpty {
                EmptyState(m: m)
            } else {
                Text("Pick a VPN").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity).background(UI.canvas)
            }
        }
        .toolbar {
            ToolbarItem {
                Button { m.refresh(); m.live.fetchGeo(force: true) } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Refresh status")
            }
        }
        .tint(UI.accent)
        .frame(minWidth: 920, minHeight: 640)
        .onChange(of: m.focus) { _, f in if let f { sel = f; m.focus = nil } }
        .onChange(of: store.vpns.map(\.id)) { _, ids in if !ids.contains(sel), let f = ids.first { sel = f } }
        .onAppear {
            m.openMain = { openWindow(id: "main") }; NSApp.setActivationPolicy(.regular)
            if !vpns.contains(where: { $0.id == sel }), let f = vpns.first { sel = f.id }
            // First run of a fresh install: no VPNs and setup never finished.
            if store.vpns.isEmpty && !UserDefaults.standard.bool(forKey: "setupDone") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { m.showSetup = true }
            }
        }
        .sheet(isPresented: $m.showSetup) { SetupView { m.showSetup = false } }
        .sheet(isPresented: $m.adding) {
            AddConnectionView { v in
                if let v { store.save(v); sel = v.id; m.refresh(); m.flash("Added \(v.name)") }
                m.adding = false
            }
        }
        .sheet(item: $m.editing) { v in
            VPNEditor(v: v) { out in
                if let out { store.save(out); m.flash("Saved \(out.name)") }
                m.editing = nil
            }
        }
        .overlay(alignment: .top) {
            if m.showSwitcher {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.12).ignoresSafeArea().onTapGesture { m.showSwitcher = false }
                    Switcher(m: m) { id, tab in sel = id; m.requestedTab = tab }
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(UI.hairline))
                        .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
                        .padding(.top, 70)
                        .transition(.scale(scale: 0.97).combined(with: .opacity))
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let t = m.toast { Toast(text: t).padding(.bottom, 22).transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.snappy(duration: 0.2), value: m.showSwitcher)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ n: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(openURL(_:_:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        signal(SIGPIPE, SIG_IGN)
        _ = Model.shared
        // Opened at login: stay in the menu bar unless asked otherwise.
        if CommandLine.arguments.contains("--login") && Pref.bool(Pref.startHidden) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                for w in NSApp.windows where w.styleMask.contains(.titled) { w.close() }
                if !Pref.bool(Pref.showDock) { NSApp.setActivationPolicy(.accessory) }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            guard let w = n.object as? NSWindow, w.styleMask.contains(.titled), !Pref.bool(Pref.showDock) else { return }
            DispatchQueue.main.async {
                if !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) { NSApp.setActivationPolicy(.accessory) }
            }
        }
    }

    @objc func openURL(_ e: NSAppleEventDescriptor, _ r: NSAppleEventDescriptor) {
        guard let s = e.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let u = URL(string: s) else { return }
        Model.shared.handle(u)
    }

    /// Double-clicked .vpnhub profiles.
    func application(_ app: NSApplication, open urls: [URL]) {
        var ids: [String] = []
        for u in urls where u.isFileURL {
            if let added = try? Store.shared.importProfile(from: u) { ids += added.map(\.id) }
            else { Model.shared.flash("\(u.lastPathComponent) isn't a VPN Hub profile") }
        }
        guard let first = ids.first else { return }
        Model.shared.show(first)
        Model.shared.flash(ids.count == 1 ? "Imported \(Store.shared.vpn(first)?.name ?? "profile")" : "Imported \(ids.count) VPNs")
        Model.shared.refresh()
    }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { Model.shared.show() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        let running = Model.shared.runningJobs
        guard !running.isEmpty else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Quit VPN Hub?"
        a.informativeText = "\(running.map(\.name).joined(separator: ", ")) is running inside VPN Hub and will disconnect."
        a.addButton(withTitle: "Quit and Disconnect")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

struct VPNCommands: Commands {
    @ObservedObject var m = Model.shared
    @ObservedObject var store = Store.shared
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("Refresh Status") { m.refresh() }.keyboardShortcut("r")
        }
        CommandMenu("VPN") {
            Button("Quick Switch…") { m.show(); m.showSwitcher = true }.keyboardShortcut("k")
            Button("Add Connection…") { m.show(); m.adding = true }.keyboardShortcut("n")
            Button("Import Profile…") { m.show(); if let id = Profiles.importFiles().first { m.focus = id } }
            Button("Set Up VPN Hub…") { m.show(); m.showSetup = true }
            Button("Edit Details…") {
                if let id = m.focusID, let v = store.vpn(id) { m.editing = v }
            }.keyboardShortcut("e")
            Divider()
            ForEach(Array(store.vpns.prefix(9).enumerated()), id: \.element.id) { i, v in
                Button(v.name) { m.show(v.id) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
            }
            Divider()
            Button("Disconnect All") { m.disconnectAll() }.disabled(m.connected.isEmpty)
        }
    }
}

@main
struct VPNHubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject var m = Model.shared
    var body: some Scene {
        Window("VPN Hub", id: "main") { ContentView() }
            .windowToolbarStyle(.unified(showsTitle: false))
            .defaultSize(width: 1240, height: 840)
            .commands { VPNCommands() }
        MenuBarExtra {
            MenuContent(m: m)
        } label: {
            MenuBarLabel(m: m)
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView() }
    }
}
