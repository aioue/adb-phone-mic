// Renders Phone Mic's icons: the menu bar icons and, from the same glyph, the app icon layer.
// Usage: swift render-icons.swift <app layer png> <tray dir>
// - The app icon layer: the menu bar glyph in flat neon cyan (see the last section).
// - The menu bar icons, 18 pt at 1x and 2x (tray-<state>.png, tray-<state>@2x.png): see the
//   section below.
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let layerOut = CommandLine.arguments[1]
let trayDir = CommandLine.arguments[2]
let space = CGColorSpace(name: CGColorSpace.sRGB)!

/// A transparent canvas drawn y-down like SVG.
func canvas(_ w: Int, _ h: Int) -> CGContext {
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)
    return c
}

func save(_ img: CGImage, _ path: String) {
    let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil)
    precondition(CGImageDestinationFinalize(d))
}

// ---- menu bar template icons ----
// Black on transparent, used as template images so macOS tints them for light and dark menu bars.
// 18 pt, the standard menu bar glyph size. A rounded phone outline at the back left and a symbol
// in front of its lower right corner, with a clear gap cut around the symbol: a template icon is one
// colour, so a gap (not a drop shadow, which would render as a grey smudge) is what shows "in front".
// The front symbol carries the state: a mic for idle and live (the agent dims idle with
// appearsDisabled), a slashed mic when every mic is muted, an exclamation mark in a circle when
// something needs attention. Chosen from rendered options on 2026-12-12 (option "A, rounded phone").
enum State: String, CaseIterable { case idle, live, paused, attention }
let trayPt: CGFloat = 18  // keep in step with trayImage in phone-mic-agent.swift

/// The front symbol for a state, drawn as paths (no SF Symbols: Apple's licence bars them, and
/// look-alikes, from app icons and logos, and this glyph is the app icon). Centred at c, h points
/// tall, y up. `grow` widens every part by that much on each side: drawn with .destinationOut it cuts
/// the gap around the symbol out of the phone.
func frontSymbol(_ st: State, centre c: CGPoint, height h: CGFloat, grow g: CGFloat) {
    func stroke(_ p: NSBezierPath, _ w: CGFloat) { p.lineWidth = w + 2 * g; p.lineCapStyle = .round; p.stroke() }
    func fill(_ p: NSBezierPath) { p.fill(); if g > 0 { stroke(p, 0) } }
    if st == .attention {
        // A filled circle with the exclamation mark cut out of it.
        fill(NSBezierPath(ovalIn: NSRect(x: c.x - h / 2, y: c.y - h / 2, width: h, height: h)))
        if g == 0 {
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            stroke(NSBezierPath.line(CGPoint(x: c.x, y: c.y + h * 0.26), CGPoint(x: c.x, y: c.y - h * 0.04)), h * 0.14)
            NSBezierPath(ovalIn: NSRect(x: c.x - h * 0.08, y: c.y - h * 0.31, width: h * 0.16, height: h * 0.16)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
        }
        return
    }
    // The microphone: a capsule head in a U-shaped cradle on a short stem and a thin foot. Proportions
    // (of the total height h) follow the earlier SF Symbols glyph by eye, measured off its render, so
    // the menu bar icon still reads the same; the paths are drawn here.
    let top = c.y + h / 2, bottom = c.y - h / 2, line = h * 0.104
    let headW = h * 0.333, headH = h * 0.625
    let head = NSRect(x: c.x - headW / 2, y: top - headH, width: headW, height: headH)
    fill(NSBezierPath(roundedRect: head, xRadius: headW / 2, yRadius: headW / 2))
    let r = h * 0.323  // cradle radius, to the middle of its line
    let cy = top - h * 0.406
    let u = NSBezierPath()
    u.move(to: CGPoint(x: c.x - r, y: top - h * 0.375))
    u.line(to: CGPoint(x: c.x - r, y: cy))
    u.appendArc(withCenter: CGPoint(x: c.x, y: cy), radius: r, startAngle: 180, endAngle: 360, clockwise: false)
    u.line(to: CGPoint(x: c.x + r, y: top - h * 0.375))
    stroke(u, line)
    // Stem and foot in the cradle's line weight with the same round ends, so the mic reads as one
    // stroke.
    let footY = bottom + line / 2
    stroke(NSBezierPath.line(CGPoint(x: c.x, y: cy - r), CGPoint(x: c.x, y: footY)), line)
    stroke(NSBezierPath.line(CGPoint(x: c.x - h * 0.22, y: footY), CGPoint(x: c.x + h * 0.22, y: footY)), line)
    if st == .paused {
        // The slash, with its own gap cut through the mic first.
        let a = CGPoint(x: c.x - h * 0.45, y: top - h * 0.02), b = CGPoint(x: c.x + h * 0.45, y: bottom + h * 0.02)
        if g == 0 {
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            stroke(NSBezierPath.line(a, b), line + h * 0.16)
            NSGraphicsContext.current?.compositingOperation = .sourceOver
        }
        stroke(NSBezierPath.line(a, b), line)
    }
}

extension NSBezierPath {
    static func line(_ a: CGPoint, _ b: CGPoint) -> NSBezierPath { let p = NSBezierPath(); p.move(to: a); p.line(to: b); return p }
}

/// The glyph for a state, black on transparent, px pixels square (the 18 pt design scaled to fit).
func glyph(_ st: State, px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: trayPt, height: trayPt)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Phone: 9 x 14.5 pt, 1.45 pt line (the weight of SF Symbols' phone at this size), 2.3 pt corners.
    let w: CGFloat = 1.45
    let body = NSBezierPath(roundedRect: NSRect(x: 2.5, y: 2.25, width: 9, height: 14.5).insetBy(dx: w / 2, dy: w / 2),
                            xRadius: 2.3, yRadius: 2.3)
    body.lineWidth = w
    NSColor.black.setStroke(); body.stroke()
    // Front symbol, centred 1.1 pt right of the phone's right edge (11.5 pt) and low, so the phone's
    // top half stays whole. The gap: the symbol grown by 1.4 pt, cut out of the phone.
    let c = CGPoint(x: 12.6, y: 6.6), h: CGFloat = st == .attention ? 9.5 : 9.6
    NSColor.black.set()
    NSGraphicsContext.current?.compositingOperation = .destinationOut
    frontSymbol(st, centre: c, height: h, grow: 1.4)
    NSGraphicsContext.current?.compositingOperation = .sourceOver
    frontSymbol(st, centre: c, height: h, grow: 0)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for s in State.allCases {
    for (scale, suffix) in [(CGFloat(1), ""), (CGFloat(2), "@2x")] {
        let png = glyph(s, px: Int(trayPt * scale)).representation(using: .png, properties: [:])!
        try! png.write(to: URL(fileURLWithPath: "\(trayDir)/tray-\(s.rawValue)\(suffix).png"))
    }
}

// ---- app icon layer ----
// The menu bar glyph (live state) in flat neon cyan on a transparent 1024 canvas: the layer image of
// PhoneMic.icon, so the app icon (System Settings, notifications, alerts) and the menu bar icon are
// one drawing. Neon cyan (0, 0.941, 1) on a near-black tile. No glow: a halo looked
// blurry at notification size (31 px). The
// glyph fills the middle 720 px of the icon's rounded square.
do {
    let size = 720, canvasPx = 1024
    let mask = glyph(.live, px: size).cgImage!
    let c = canvas(canvasPx, canvasPx)
    let cyan = CGColor(srgbRed: 0, green: 0.941, blue: 1, alpha: 1)
    let at = CGRect(x: (canvasPx - size) / 2, y: (canvasPx - size) / 2, width: size, height: size)
    // A cyan copy of the glyph: fill cyan, keep only where the glyph is opaque.
    let tint = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    tint.clip(to: CGRect(x: 0, y: 0, width: size, height: size), mask: mask)
    tint.setFillColor(cyan); tint.fill(CGRect(x: 0, y: 0, width: size, height: size))
    let neon = tint.makeImage()!
    // canvas() is y-down; draw the image the right way up.
    c.translateBy(x: 0, y: CGFloat(canvasPx)); c.scaleBy(x: 1, y: -1)
    c.draw(neon, in: at)
    save(c.makeImage()!, layerOut)
}
