// Proton-style connection map: you → customer site, exit point, animated packets.
import SwiftUI
import CoreLocation

extension SiteInfo { var coord: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) } }

// MARK: - geo math

func distKm(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
    CLLocation(latitude: a.latitude, longitude: a.longitude)
        .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) / 1000
}

/// Great-circle points from a to b.
func arc(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, n: Int = 64) -> [CLLocationCoordinate2D] {
    func v(_ c: CLLocationCoordinate2D) -> (Double, Double, Double) {
        let la = c.latitude * .pi / 180, lo = c.longitude * .pi / 180
        return (cos(la) * cos(lo), cos(la) * sin(lo), sin(la))
    }
    let p = v(a), q = v(b)
    let d = acos(max(-1, min(1, p.0 * q.0 + p.1 * q.1 + p.2 * q.2)))
    if d < 1e-6 { return [a, b] }
    return (0...n).map { i in
        let t = Double(i) / Double(n)
        let s1 = sin((1 - t) * d) / sin(d), s2 = sin(t * d) / sin(d)
        let x = s1 * p.0 + s2 * q.0, y = s1 * p.1 + s2 * q.1, z = s1 * p.2 + s2 * q.2
        return .init(latitude: atan2(z, sqrt(x * x + y * y)) * 180 / .pi, longitude: atan2(y, x) * 180 / .pi)
    }
}

// MARK: - flags

func countryName(_ code: String) -> String {
    Locale.current.localizedString(forRegionCode: code) ?? code
}

struct FlagBadge: View {
    let code: String
    var size: CGFloat = 22
    var body: some View {
        Group {
            if code.count == 2 {
                Text(Geo.flag(code)).font(.system(size: size * 1.5)).frame(width: size, height: size)
            } else {
                Image(systemName: "globe").font(.system(size: size * 0.6)).foregroundStyle(.secondary)
                    .frame(width: size, height: size).background(Color.primary.opacity(0.06))
            }
        }
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
    }
}

// MARK: - pins

struct PulsePin: View {
    let color: Color
    var size: CGFloat = 12
    var pulsing = true
    @State private var go = false
    @ObservedObject private var vis = Model.shared.visibleFlag
    var body: some View {
        ZStack {
            if pulsing {
                Circle().fill(color.opacity(0.35))
                    .frame(width: size * 3.2, height: size * 3.2)
                    .scaleEffect(go ? 1 : 0.3).opacity(go ? 0 : 1)
                    .animation(go ? .easeOut(duration: 1.8).repeatForever(autoreverses: false) : nil, value: go)
            }
            Circle().fill(color).frame(width: size, height: size)
                .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                .shadow(color: color.opacity(0.5), radius: 4)
        }
        .frame(width: size * 3.2, height: size * 3.2)
        .onAppear { go = vis.value }
        .onChange(of: vis.value) { _, v in go = v }
    }
}

struct PinLabel: View {
    let title: String
    let sub: String?
    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.system(size: 10.5, weight: .semibold))
            if let sub { Text(sub).font(.system(size: 9.5)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

// MARK: - map (drawn by hand: dotted continents, no map service needed)

/// 0.5° land grid, parsed once from landmask.swift.
let landGrid: [[Bool]] = landRows.map { row in
    row.flatMap { ch -> [Bool] in
        let v = Int(String(ch), radix: 16) ?? 0
        return (0..<4).map { v & (1 << (3 - $0)) != 0 }
    }
}
func isLand(_ lat: Double, _ lon: Double) -> Bool {
    let r = Int((90 - lat) * 2), c = Int(floor((lon + 180) * 2))
    guard r >= 0, r < 360 else { return false }
    return landGrid[r][((c % 720) + 720) % 720]
}

/// Equirectangular viewport: centre and how many degrees of longitude fit across.
struct Viewport: Equatable {
    var lon: Double, lat: Double, span: Double
    static func fit(_ pts: [CLLocationCoordinate2D], _ size: CGSize) -> Viewport {
        guard !pts.isEmpty, size.width > 0, size.height > 0 else { return Viewport(lon: 30, lat: 15, span: 120) }
        let lons = pts.map(\.longitude), lats = pts.map(\.latitude)
        let aspect = size.width / size.height
        let lonR = (lons.max()! - lons.min()!), latR = (lats.max()! - lats.min()!)
        let span = max(lonR * 1.7, latR * 2.2 * aspect, 115)
        // nudge the centre up a little: the bottom of the map fades under the status row
        return Viewport(lon: (lons.max()! + lons.min()!) / 2, lat: (lats.max()! + lats.min()!) / 2 + span / aspect * 0.05, span: span)
    }
    func mix(_ o: Viewport, _ t: Double) -> Viewport {
        Viewport(lon: lon + (o.lon - lon) * t, lat: lat + (o.lat - lat) * t, span: span + (o.span - span) * t)
    }
}

struct Projector {
    let vp: Viewport; let size: CGSize
    var k: Double { size.width / vp.span }
    func pt(_ lat: Double, _ lon: Double) -> CGPoint {
        CGPoint(x: (lon - vp.lon) * k + size.width / 2, y: (vp.lat - lat) * k + size.height / 2)
    }
    func pt(_ c: CLLocationCoordinate2D) -> CGPoint { pt(c.latitude, c.longitude) }
}

struct RouteMap: View {
    let v: VPN
    let phase: Phase
    @ObservedObject var live: Live

    @State private var fromVP: Viewport?
    @State private var toKey = ""
    @State private var moveStart = Date.distantPast
    @State private var lastVP: Viewport?
    @State private var moving = false
    @ObservedObject private var visible = Model.shared.visibleFlag

    var home: CLLocationCoordinate2D? { live.home?.coord ?? live.geo.coord }
    var exit: CLLocationCoordinate2D? { live.geo.coord }
    var homeCity: String { live.home?.city ?? live.geo.city }

    var target: (coord: CLLocationCoordinate2D, title: String)? {
        if let s = v.site { return (s.coord, s.name) }
        if phase == .on, let e = exit, let h = home, distKm(e, h) > 80 { return (e, live.geo.place) }
        return nil
    }
    var exitPin: CLLocationCoordinate2D? {
        guard phase == .on, let e = exit else { return nil }
        if let h = home, distKm(e, h) < 80 { return nil }
        if let t = target, distKm(e, t.coord) < 80 { return nil }
        return e
    }
    var points: [CLLocationCoordinate2D] { [home, target?.coord, exitPin].compactMap { $0 } }
    var route: [CLLocationCoordinate2D] {
        guard let h = home, let t = target else { return [] }
        return arc(h, t.coord, n: 80)
    }
    var key: String { points.map { "\(Int($0.latitude)),\(Int($0.longitude))" }.joined(separator: "|") }
    var lineColor: Color { phase == .on ? UI.good : phase.busy || phase == .input ? UI.accent : Color.secondary }

    var body: some View {
        ZStack {
            // Continents: redrawn only while the view is moving between routes.
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !moving)) { ctx in
                Canvas { g, size in drawDots(&g, size, moving ? ctx.date : .distantFuture) }
            }
            // Pins, route and packets: the only things that animate all the time.
            TimelineView(.animation(minimumInterval: phase == .on || phase.busy || phase == .input ? 1 / 24 : 1 / 12,
                                    paused: !visible.value)) { ctx in
                Canvas { g, size in draw(&g, size, ctx.date) }
            }
            // Cards, labels and flag: redrawn only while moving (they carry shadows).
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !moving)) { ctx in
                Canvas { g, size in drawPins(&g, size, moving ? ctx.date : .distantFuture) } symbols: {
                Tile(v: v, size: 30)
                    .background(RoundedRectangle(cornerRadius: 8.4, style: .continuous).fill(UI.raised))
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                    .padding(6).tag("site")
                PinLabel(title: "You", sub: homeCity.isEmpty ? nil : homeCity).padding(2).tag("youLabel")
                if let t = target { PinLabel(title: v.name, sub: t.title).padding(2).tag("siteLabel") }
                if exitPin != nil {
                    FlagBadge(code: live.geo.country, size: 20).padding(3).tag("exitFlag")
                    PinLabel(title: "Exit", sub: live.geo.city).padding(2).tag("exitLabel")
                }
            }
        }
        }
        .background(
            LinearGradient(colors: [UI.accent.opacity(0.05), UI.sunken.opacity(0.6)], startPoint: .top, endPoint: .bottom)
        )
        .onAppear { toKey = key }
        .onChange(of: key) { _, k in
            fromVP = lastVP
            moveStart = Date()
            toKey = k
            moving = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.45) { moving = false }
        }
    }

    func viewport(_ size: CGSize, _ now: Date) -> Viewport {
        let goal = Viewport.fit(points, size)
        guard let from = fromVP else { return goal }
        let t = min(1, now.timeIntervalSince(moveStart) / 1.3)
        let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2      // ease in-out
        return from.mix(goal, e)
    }

    func drawDots(_ g: inout GraphicsContext, _ size: CGSize, _ now: Date) {
        let vp = viewport(size, now)
        let P = Projector(vp: vp, size: size)
        // dots: a fixed degree grid (so they don't swim), ~7 px apart at any zoom
        let steps: [Double] = [0.5, 1, 1.5, 2, 3, 4, 6]
        let step = steps.first { $0 * P.k >= 6.5 } ?? 6
        let r = min(step * P.k * 0.3, 2.3)
        let halfLat = Double(size.height) / P.k / 2 + step, halfLon = vp.span / 2 + step
        var land = Path(), lit = Path()
        let glow = phase == .on ? target?.coord : nil
        var lat = (floor((vp.lat + halfLat) / step) * step)
        while lat > vp.lat - halfLat {
            var lon = floor((vp.lon - halfLon) / step) * step
            while lon < vp.lon + halfLon {
                if isLand(lat, lon) {
                    let p = P.pt(lat, lon)
                    let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                    if let gl = glow, abs(gl.latitude - lat) < 3.5, abs(gl.longitude - lon) < 3.5 { lit.addEllipse(in: rect) }
                    else { land.addEllipse(in: rect) }
                }
                lon += step
            }
            lat -= step
        }
        g.fill(land, with: .color(.primary.opacity(0.22)))
        g.fill(lit, with: .color(UI.good.opacity(0.65)))

    }

    func draw(_ g: inout GraphicsContext, _ size: CGSize, _ now: Date) {
        let vp = viewport(size, now)
        DispatchQueue.main.async { if lastVP != vp { lastVP = vp } }
        let P = Projector(vp: vp, size: size)
        let t = now.timeIntervalSinceReferenceDate

        // route
        let pts = route.map { P.pt($0) }
        if pts.count > 1 {
            var path = Path(); path.addLines(pts)
            if phase == .on {
                g.stroke(path, with: .color(UI.good.opacity(0.15)), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                g.stroke(path, with: .linearGradient(Gradient(colors: [.blue.opacity(0.8), UI.good]),
                                                    startPoint: pts.first!, endPoint: pts.last!),
                         style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            } else {
                let busy = phase.busy || phase == .input
                g.stroke(path, with: .color(lineColor.opacity(busy ? 0.8 : 0.45)),
                         style: StrokeStyle(lineWidth: busy ? 2 : 1.5, lineCap: .round, dash: [5, 6],
                                            dashPhase: busy ? CGFloat(-t * 28) : CGFloat(-t * 4)))
            }
            if phase == .on || phase.busy || phase == .input { packets(&g, pts, t, fast: phase != .on) }
        }

        // pins
        if let h = home {
            let p = P.pt(h)
            pulse(&g, p, .blue, t, base: 5)
            dot(&g, p, .blue, 5.5)
        }
        if let tg = target, phase == .on { pulse(&g, P.pt(tg.coord), UI.good, t, base: 16) }
    }

    func drawPins(_ g: inout GraphicsContext, _ size: CGSize, _ now: Date) {
        let P = Projector(vp: viewport(size, now), size: size)
        if let h = home {
            let p = P.pt(h)
            if let s = g.resolveSymbol(id: "youLabel") { g.draw(s, at: CGPoint(x: p.x, y: p.y + 22)) }
        }
        if let tg = target {
            let p = P.pt(tg.coord)
            if let s = g.resolveSymbol(id: "site") { g.draw(s, at: p) }
            if let s = g.resolveSymbol(id: "siteLabel") { g.draw(s, at: CGPoint(x: p.x, y: p.y + 34)) }
        }
        if let e = exitPin {
            let p = P.pt(e)
            if let s = g.resolveSymbol(id: "exitFlag") { g.draw(s, at: p) }
            if let s = g.resolveSymbol(id: "exitLabel") { g.draw(s, at: CGPoint(x: p.x, y: p.y + 28)) }
        }
    }

    func dot(_ g: inout GraphicsContext, _ p: CGPoint, _ c: Color, _ r: CGFloat) {
        g.fill(Path(ellipseIn: CGRect(x: p.x - r - 2, y: p.y - r - 2, width: (r + 2) * 2, height: (r + 2) * 2)), with: .color(.white))
        g.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(c))
    }

    func pulse(_ g: inout GraphicsContext, _ p: CGPoint, _ c: Color, _ t: Double, base: CGFloat) {
        for k in 0..<2 {
            let f = ((t / 2.0) + Double(k) * 0.5).truncatingRemainder(dividingBy: 1)
            let rr = base + CGFloat(f) * base * 2.2
            g.fill(Path(ellipseIn: CGRect(x: p.x - rr, y: p.y - rr, width: rr * 2, height: rr * 2)), with: .color(c.opacity(0.28 * (1 - f))))
        }
    }

    func packets(_ g: inout GraphicsContext, _ pts: [CGPoint], _ t: Double, fast: Bool) {
        let period = fast ? 1.1 : 2.6
        let count = fast ? 2 : 3
        for k in 0..<count {
            var f = (t / period + Double(k) / Double(count)).truncatingRemainder(dividingBy: 1)
            if !fast && k % 2 == 1 { f = 1 - f }      // both directions: two-way traffic
            let pos = f * Double(pts.count - 1)
            let i = min(Int(pos), pts.count - 2)
            let r = pos - Double(i)
            let p = CGPoint(x: pts[i].x + (pts[i + 1].x - pts[i].x) * r, y: pts[i].y + (pts[i + 1].y - pts[i].y) * r)
            let fade = sin(f * .pi)
            let c = fast ? UI.accent : UI.good
            g.fill(Path(ellipseIn: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)), with: .color(c.opacity(0.22 * fade)))
            g.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(c.opacity(fade)))
            g.fill(Path(ellipseIn: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)), with: .color(.white.opacity(fade)))
        }
    }
}

// MARK: - location card (sidebar)

struct LocationCard: View {
    @ObservedObject var m: Model
    @ObservedObject var live: Live
    @State private var copied = false
    var body: some View {
        let on = m.connected
        let g = live.geo
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill((on.isEmpty ? Color.secondary : UI.good).opacity(0.13))
                    Image(systemName: on.isEmpty ? "shield.slash" : "checkmark.shield.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(on.isEmpty ? Color.secondary : UI.good)
                        .contentTransition(.symbolEffect(.replace))
                }.frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(on.isEmpty ? "No VPN connected" : on.count == 1 ? on[0].name : "\(on.count) VPNs connected")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        .contentTransition(.opacity)
                    Text(on.isEmpty ? "Direct internet" : "Protected").font(.system(size: 11))
                        .foregroundStyle(on.isEmpty ? Color.secondary : UI.good)
                }
            }
            Rectangle().fill(UI.hairline).frame(height: 1)
            HStack(alignment: .center, spacing: 10) {
                FlagBadge(code: g.country, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(g.city.isEmpty ? (g.ip == "…" ? "Locating…" : "Location unavailable") : g.city).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    Text([g.country.isEmpty ? "" : countryName(g.country), g.provider].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            Button { copy(g.ip); copied = true; DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { copied = false } } label: {
                HStack(spacing: 6) {
                    Text("IP").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.tertiary)
                    Text(g.ip).font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .contentTransition(.numericText())
                    Spacer(minLength: 0)
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(copied ? UI.good : Color.secondary)
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.05)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Your public IP — click to copy")
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(UI.raised.opacity(0.7)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(UI.hairline))
        .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 6)
        .animation(.snappy, value: on.map(\.id))
        .animation(.snappy, value: g.ip)
    }
}
