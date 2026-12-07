// Runs `vpn up/down <id>` inside VPN Hub instead of a Terminal window.
// The CLI runs under /usr/bin/script, which gives it a real pseudo-terminal, so
// `read -p`, sudo and openconnect prompts all work. Prompts are surfaced in the
// app as an inline field; output becomes log lines.
import SwiftUI
import AppKit

struct LogLine: Identifiable, Equatable, Codable {
    enum Kind: String, Codable { case out, prompt, input, info, ok, warn, err }
    var id = UUID()
    var at = Date()
    var text: String
    var kind: Kind
}

struct Prompt: Equatable {
    let text: String
    let secret: Bool
    let enterOnly: Bool
    /// "Username [paic4]:" -> "paic4"
    var suggestion: String? {
        guard let r = text.range(of: #"\[([^\]]+)\]"#, options: .regularExpression) else { return nil }
        return String(text[r].dropFirst().dropLast())
    }
}

final class Job: ObservableObject {
    let vpnID: String
    @Published private(set) var lines: [LogLine] = []
    @Published private(set) var prompt: Prompt?
    @Published private(set) var running = false
    @Published private(set) var lastExit: Int32?
    /// The last run ended because the user stopped it.
    private(set) var lastStopped = false

    var onPrompt: (() -> Void)?
    var onExit: ((Int32) -> Void)?

    private var proc: Process?
    private var input: FileHandle?
    private var buf = ""
    private var pendingEcho: String?
    private var partialCheck: DispatchWorkItem?
    private var saveWork: DispatchWorkItem?

    init(id: String) {
        vpnID = id
        if let d = try? Data(contentsOf: Paths.log(id)), let l = try? JSONDecoder.iso.decode([LogLine].self, from: d) {
            lines = l
            if !l.isEmpty { lines.append(LogLine(text: "", kind: .info)) }
        }
    }

    private func persist() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let keep = Array(self.lines.suffix(400))
            if let d = try? JSONEncoder.iso.encode(keep) { try? d.write(to: Paths.log(self.vpnID), options: .atomic) }
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    /// Last non-secret answer typed for a prompt like this one (e.g. a gateway username).
    func remembered(_ p: Prompt) -> String? {
        guard !p.secret, !p.enterOnly, Pref.bool(Pref.rememberAnswers) else { return nil }
        return UserDefaults.standard.string(forKey: Job.key(vpnID, p))
    }
    static func key(_ id: String, _ p: Prompt) -> String {
        "answer.\(id)." + p.text.lowercased().replacingOccurrences(of: #"\[[^\]]*\]|[^a-z]"#, with: "", options: .regularExpression)
    }
    var lastError: String? { lines.last { $0.kind == .err }?.text }
    private var stopping = false

    var text: String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return lines.map { "\(f.string(from: $0.at))  \($0.text)" }.joined(separator: "\n")
    }

    func log(_ s: String, _ k: LogLine.Kind = .info) {
        lines.append(LogLine(text: s, kind: k))
        if lines.count > 800 { lines.removeFirst(lines.count - 800) }
        persist()
    }

    func clear() { if !running { lines = []; persist() } }

    func start(_ args: [String], title: String) {
        guard !running else { return }
        if !lines.isEmpty { log("", .info) }
        log(title, .info)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        p.arguments = ["-q", "/dev/null", "/bin/bash"] + args      // args[0] is the script
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        p.environment = env
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        p.standardError = o
        o.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { self?.feed(s) }
        }
        p.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            // let the last output drain first
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.finish(code) }
        }
        do { try p.run() } catch {
            log("Couldn't start: \(error.localizedDescription)", .err)
            return
        }
        proc = p
        input = i.fileHandleForWriting
        running = true
        prompt = nil
        lastExit = nil
    }

    func answer(_ s: String) {
        guard let p = prompt, running else { return }
        write(s + "\n")
        if p.enterOnly { log("Continued", .input) }
        else if p.secret { log("••••••••", .input) }
        else {
            log(s.isEmpty ? (p.suggestion.map { "\($0) (default)" } ?? "(empty)") : s, .input)
            pendingEcho = s
            if !s.isEmpty, Pref.bool(Pref.rememberAnswers) { UserDefaults.standard.set(s, forKey: Job.key(vpnID, p)) }
        }
        prompt = nil
    }

    /// Ctrl-C to the foreground program (sudo forwards it to openconnect).
    func interrupt() {
        guard running else { return }
        prompt = nil
        stopping = true
        write("\u{03}")
        let p = proc
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if let p, p.isRunning, self?.proc === p { p.terminate() }
        }
    }

    private func write(_ s: String) {
        guard let h = input else { return }
        try? h.write(contentsOf: Data(s.utf8))
    }

    private func feed(_ raw: String) {
        var s = raw.replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || $0.value >= 32 }))
        buf += s
        while let r = buf.range(of: "\n") {
            let line = String(buf[..<r.lowerBound])
            buf.removeSubrange(..<r.upperBound)
            emit(line)
        }
        partialCheck?.cancel()
        if !buf.trimmingCharacters(in: .whitespaces).isEmpty {
            let w = DispatchWorkItem { [weak self] in self?.checkPartial() }
            partialCheck = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
        }
    }

    private func checkPartial() {
        let t = buf.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, running else { return }
        let l = t.lowercased()
        if t.hasSuffix(":") || t.hasSuffix("?") || t.hasSuffix("]") || t.hasSuffix("...") || l.contains("press enter") {
            buf = ""
            let secret = ["password", "passcode", "token", "code", "pin:", "otp", "secret"].contains { l.contains($0) }
            log(t, .prompt)
            prompt = Prompt(text: t, secret: secret && !l.contains("press enter"), enterOnly: l.contains("press enter"))
            onPrompt?()
        }
    }

    private func emit(_ raw: String) {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t == "^C" { return }
        if let e = pendingEcho, t == e { pendingEcho = nil; return }
        pendingEcho = nil
        let l = t.lowercased()
        if t.hasPrefix("==") {
            log(t.trimmingCharacters(in: CharacterSet(charactersIn: "= ")), .info)
        } else if t.hasPrefix(">>") {
            log(String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces), .warn)
        } else if l.contains("error") || l.contains("failed") || l.contains("couldn't") || l.contains("not installed") || l.hasPrefix("unknown") {
            log(t, .err)
        } else if l.contains("established") || l.hasPrefix("connected") || l.contains("status update: connected") || l.contains("already connected") {
            log(t, .ok)
        } else {
            log(t, .out)
        }
    }

    private func finish(_ code: Int32) {
        guard running else { return }
        if !buf.trimmingCharacters(in: .whitespaces).isEmpty { emit(buf) }
        buf = ""
        partialCheck?.cancel()
        running = false
        prompt = nil
        lastExit = code
        proc = nil
        input = nil
        lastStopped = stopping
        if stopping { log("Stopped", .info) }
        else { log(code == 0 ? "Done" : "Finished with an error (exit \(code))", code == 0 ? .ok : .warn) }
        stopping = false
        onExit?(code)
    }
}
