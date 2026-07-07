import AppKit

// Generates AppIcon.iconset/ — a Claude-orange rounded square with a white
// asterisk (6 spokes). Run via `swift makeicon.swift`, then `iconutil -c icns`.

let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
]

let outDir = "AppIcon.iconset"
let fm = FileManager.default
try? fm.removeItem(atPath: outDir)
try! fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.05
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let bg = NSBezierPath(roundedRect: rect, xRadius: s * 0.21, yRadius: s * 0.21)
    NSGradient(starting: NSColor(calibratedRed: 0.92, green: 0.56, blue: 0.40, alpha: 1),
               ending: NSColor(calibratedRed: 0.73, green: 0.34, blue: 0.20, alpha: 1))!
        .draw(in: bg, angle: -90)

    let c = NSPoint(x: s / 2, y: s / 2)
    let r = s * 0.27
    let star = NSBezierPath()
    for i in 0..<6 {
        let a = CGFloat(i) * .pi / 3 + .pi / 2
        star.move(to: c)
        star.line(to: NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)))
    }
    star.lineWidth = s * 0.085
    star.lineCapStyle = .round
    NSColor.white.setStroke()
    star.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for (px, name) in sizes {
    let rep = draw(px)
    try! rep.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: outDir + "/" + name))
}
print("wrote \(outDir)")
