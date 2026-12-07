// Renders the VPN Hub app icon: icon.swift <out.png> (1024 px)
import AppKit

let px = 1024
let out = CommandLine.arguments[1]
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let s = CGFloat(px)
let body = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
let squircle = NSBezierPath(roundedRect: body, xRadius: s * 0.18, yRadius: s * 0.18)

// soft drop shadow
let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.35)
sh.shadowBlurRadius = s * 0.03; sh.shadowOffset = NSSize(width: 0, height: -s * 0.012)
NSGraphicsContext.saveGraphicsState(); sh.set()
NSColor.black.setFill(); squircle.fill()
NSGraphicsContext.restoreGraphicsState()

// background gradient: indigo -> blue -> teal
NSGradient(colors: [NSColor(red: 0.33, green: 0.22, blue: 0.86, alpha: 1),
                    NSColor(red: 0.16, green: 0.45, blue: 0.98, alpha: 1),
                    NSColor(red: 0.05, green: 0.80, blue: 0.78, alpha: 1)])!.draw(in: squircle, angle: -60)

// top sheen
NSGraphicsContext.saveGraphicsState(); squircle.addClip()
NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
// faint network rings
for (i, r) in [0.62, 0.48, 0.34].enumerated() {
    let d = s * CGFloat(r)
    let ring = NSBezierPath(ovalIn: NSRect(x: s / 2 - d / 2, y: s / 2 - d / 2 - s * 0.01, width: d, height: d))
    ring.lineWidth = s * 0.006
    NSColor.white.withAlphaComponent(0.10 + Double(i) * 0.04).setStroke(); ring.stroke()
}
NSGraphicsContext.restoreGraphicsState()

// shield glyph
let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.36, weight: .semibold)
    .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(red: 0.20, green: 0.38, blue: 0.95, alpha: 1), .white]))
if let sym = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
    let sz = sym.size
    let g = NSShadow(); g.shadowColor = NSColor.black.withAlphaComponent(0.25)
    g.shadowBlurRadius = s * 0.02; g.shadowOffset = NSSize(width: 0, height: -s * 0.008)
    NSGraphicsContext.saveGraphicsState(); g.set()
    sym.draw(in: NSRect(x: (s - sz.width) / 2, y: (s - sz.height) / 2 - s * 0.01, width: sz.width, height: sz.height))
    NSGraphicsContext.restoreGraphicsState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
