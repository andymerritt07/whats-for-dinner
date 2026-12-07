// Draws the app icon: a green tile with a plate, fork and knife.
// Usage: swift make-icon.swift <output.iconset>
//        swift make-icon.swift <dir> --touch   (full-bleed phone icons: icon-180.png, icon-512.png)
import Cocoa

let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let touch = CommandLine.arguments.contains("--touch")

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ink = NSColor.white
    let mustard = NSColor(red: 0.184, green: 0.522, blue: 0.353, alpha: 1)
    let paper = NSColor(red: 0.973, green: 0.984, blue: 0.957, alpha: 1)
    let stamp = NSColor(red: 0.184, green: 0.522, blue: 0.353, alpha: 0.35)

    // macOS icon grid: content inset ~10%
    // Phones round the corners themselves, so touch icons fill the square.
    let inset = touch ? 0 : s * 0.1
    let tile = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let r = touch ? 0 : tile.width * 0.225
    let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.01); shadow.shadowBlurRadius = s * 0.02
    NSGraphicsContext.saveGraphicsState(); shadow.set()
    mustard.setFill(); NSBezierPath(roundedRect: tile, xRadius: r, yRadius: r).fill()
    NSGraphicsContext.restoreGraphicsState()
    ink.setStroke()
    let border = NSBezierPath(roundedRect: tile.insetBy(dx: s * 0.012, dy: s * 0.012), xRadius: r, yRadius: r)
    border.lineWidth = 0

    // plate
    let c = NSPoint(x: s / 2, y: s / 2)
    let pr = tile.width * (touch ? 0.24 : 0.27)
    paper.setFill()
    let plate = NSBezierPath(ovalIn: NSRect(x: c.x - pr, y: c.y - pr, width: pr * 2, height: pr * 2))
    plate.fill()
    let ir = pr * 0.68
    let inner = NSBezierPath(ovalIn: NSRect(x: c.x - ir, y: c.y - ir, width: ir * 2, height: ir * 2))
    inner.lineWidth = s * 0.012; stamp.setStroke(); inner.stroke()

    // fork (left) and knife (right)
    ink.setFill()
    let h = tile.height * 0.62, w = s * 0.034, y0 = c.y - h / 2
    let fx = c.x - pr - s * 0.085
    NSBezierPath(roundedRect: NSRect(x: fx - w / 2, y: y0, width: w, height: h * 0.62), xRadius: w / 2, yRadius: w / 2).fill()
    for i in -1...1 {
        let tx = fx + CGFloat(i) * w * 0.95
        NSBezierPath(roundedRect: NSRect(x: tx - w * 0.28, y: y0 + h * 0.6, width: w * 0.56, height: h * 0.4), xRadius: w * 0.28, yRadius: w * 0.28).fill()
    }
    NSBezierPath(roundedRect: NSRect(x: fx - w * 1.3, y: y0 + h * 0.56, width: w * 2.6, height: w * 0.7), xRadius: w * 0.35, yRadius: w * 0.35).fill()
    let kx = c.x + pr + s * 0.085
    NSBezierPath(roundedRect: NSRect(x: kx - w / 2, y: y0, width: w, height: h * 0.55), xRadius: w / 2, yRadius: w / 2).fill()
    let blade = NSBezierPath()
    blade.move(to: NSPoint(x: kx - w * 0.75, y: y0 + h * 0.5))
    blade.line(to: NSPoint(x: kx + w * 0.75, y: y0 + h * 0.5))
    blade.curve(to: NSPoint(x: kx - w * 0.2, y: y0 + h), controlPoint1: NSPoint(x: kx + w * 1.1, y: y0 + h * 0.8), controlPoint2: NSPoint(x: kx + w * 0.4, y: y0 + h))
    blade.line(to: NSPoint(x: kx - w * 0.75, y: y0 + h * 0.98))
    blade.close(); blade.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

if touch {
    for px in [180, 512] { try! draw(px).write(to: out.appendingPathComponent("icon-\(px).png")) }
    exit(0)
}
for base in [16, 32, 128, 256, 512] {
    try! draw(base).write(to: out.appendingPathComponent("icon_\(base)x\(base).png"))
    try! draw(base * 2).write(to: out.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
