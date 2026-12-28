// Draws the app icon and writes Resources/AppIcon.icns, and the iPhone app's full-bleed icon
// (iOS/CutRepeaterPhone/Assets.xcassets/AppIcon.appiconset/AppIcon.png).
// Run: swift scripts/make_icon.swift   (from the project root)
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let outDir = root.appendingPathComponent("Resources")
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Draws on a 1024×1024 canvas (scaled to `px`). `fullBleed`: the tile fills the square with no rounded
/// corners or shadow (iOS rounds the corners itself).
func render(px: Int, fullBleed: Bool = false) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    if fullBleed {  // the 824pt tile scaled up to the whole square
        ctx.scaleBy(x: 1024 / 824, y: 1024 / 824)
        ctx.translateBy(x: -100, y: -100)
    }

    // Background tile (macOS grid: 824pt tile centred in 1024 with a soft shadow).
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = fullBleed ? NSBezierPath(rect: tile) : NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    ctx.saveGState()
    if !fullBleed {
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    }
    color(0x1B2033).setFill()
    tilePath.fill()
    ctx.restoreGState()
    NSGradient(starting: color(0x2C3557), ending: color(0x12151F))!.draw(in: tilePath, angle: -90)

    tilePath.addClip()

    // Waveform: speech bursts separated by pauses, with sentence boundaries in the pauses.
    let bursts: [(CGFloat, CGFloat, UInt32)] = [(190, 400, 0x5DA9E9), (450, 640, 0xF2B84B), (690, 840, 0x6FD08C)]
    let mid: CGFloat = 440
    for (a, b, c) in bursts {
        var x = a
        var k = 0
        while x + 16 <= b {
            let f = (x - a) / (b - a)
            let envelope = sin(f * .pi)
            let wobble = 0.55 + 0.45 * abs(sin(CGFloat(k) * 1.7 + a))
            let h = max(18, 230 * envelope * wobble)
            color(c).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: mid - h, width: 16, height: h * 2), xRadius: 8, yRadius: 8).fill()
            x += 26
            k += 1
        }
    }
    // Sentence boundaries.
    for x in [CGFloat(425), 665] {
        let line = NSBezierPath()
        line.move(to: NSPoint(x: x, y: 170))
        line.line(to: NSPoint(x: x, y: 710))
        line.lineWidth = 12
        line.setLineDash([34, 20], count: 2, phase: 0)
        color(0xFF8A2A).setStroke()
        line.stroke()
    }

    // Repeat symbol above.
    let config = NSImage.SymbolConfiguration(pointSize: 170, weight: .bold)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "repeat", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let s = sym.size
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: NSColor.black.withAlphaComponent(0.5).cgColor)
        sym.draw(in: NSRect(x: 512 - s.width / 2, y: 790 - s.height / 2, width: s.width, height: s.height))
        ctx.restoreGState()
    }

    // Subtle top highlight.
    NSGradient(starting: NSColor.white.withAlphaComponent(0.10), ending: .clear)!
        .draw(in: NSRect(x: 100, y: 600, width: 824, height: 324), angle: -90)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try render(px: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(px: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try render(px: 1024).write(to: outDir.appendingPathComponent("AppIcon.png"))

// iPhone: one 1024 px opaque PNG (no alpha channel, as the App Store wants).
let iosDir = root.appendingPathComponent("iOS/CutRepeaterPhone/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: iosDir, withIntermediateDirectories: true)
let full = NSBitmapImageRep(data: render(px: 1024, fullBleed: true))!.cgImage!
let opaque = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
opaque.draw(full, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
try NSBitmapImageRep(cgImage: opaque.makeImage()!).representation(using: .png, properties: [:])!
    .write(to: iosDir.appendingPathComponent("AppIcon.png"))
try Data("""
{
  "images" : [ { "filename" : "AppIcon.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" } ],
  "info" : { "author" : "xcode", "version" : 1 }
}
""".utf8).write(to: iosDir.appendingPathComponent("Contents.json"))
try Data(#"{ "info" : { "author" : "xcode", "version" : 1 } }"#.utf8)
    .write(to: iosDir.deletingLastPathComponent().appendingPathComponent("Contents.json"))
print("Wrote iOS/CutRepeaterPhone/Assets.xcassets")

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
