import AppKit

// Draws the app icon: two overlapping circles, one per Mac, on a warm off-white tile.
let out = CommandLine.arguments[1]
let sizes = [16, 32, 64, 128, 256, 512, 1024]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let tile = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset), xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(red: 0.99, green: 0.97, blue: 0.94, alpha: 1), NSColor(red: 0.95, green: 0.92, blue: 0.88, alpha: 1)])!.draw(in: tile, angle: -90)
    let r = s * 0.2
    let cy = s * 0.5
    let coral = NSColor(red: 0.98, green: 0.42, blue: 0.29, alpha: 1)
    let blue = NSColor(red: 0.23, green: 0.62, blue: 0.98, alpha: 0.92)
    coral.setFill()
    NSBezierPath(ovalIn: NSRect(x: s * 0.5 - r * 1.45, y: cy - r, width: 2 * r, height: 2 * r)).fill()
    NSGraphicsContext.current?.compositingOperation = .multiply
    blue.setFill()
    NSBezierPath(ovalIn: NSRect(x: s * 0.5 - r * 0.55, y: cy - r, width: 2 * r, height: 2 * r)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for px in sizes {
    let data = draw(px)
    if px <= 512 { try! data.write(to: URL(fileURLWithPath: "\(out)/icon_\(px)x\(px).png")) }
    if px >= 32 { try! data.write(to: URL(fileURLWithPath: "\(out)/icon_\(px / 2)x\(px / 2)@2x.png")) }
}
