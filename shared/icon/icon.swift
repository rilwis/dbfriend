// Draws the icon. From this folder: swift icon.swift out.iconset && iconutil -c icns out.iconset -o ../../mac/Resources/AppIcon.icns
import AppKit

let dir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for (size, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2)] {
    let px = CGFloat(size * scale), u = px / 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px), pixelsHigh: Int(px), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u), xRadius: 185 * u, yRadius: 185 * u)
    NSGradient(starting: NSColor(red: 0.20, green: 0.62, blue: 0.98, alpha: 1), ending: NSColor(red: 0.10, green: 0.33, blue: 0.86, alpha: 1))!.draw(in: tile, angle: -90)
    // A cylinder made of three discs
    for (i, y) in [300, 440, 580].enumerated() {
        let y = CGFloat(y)
        let body = NSBezierPath()
        body.move(to: NSPoint(x: 280 * u, y: (y + 110) * u))
        body.line(to: NSPoint(x: 280 * u, y: y * u))
        body.curve(to: NSPoint(x: 744 * u, y: y * u), controlPoint1: NSPoint(x: 280 * u, y: (y - 100) * u), controlPoint2: NSPoint(x: 744 * u, y: (y - 100) * u))
        body.line(to: NSPoint(x: 744 * u, y: (y + 110) * u))
        body.curve(to: NSPoint(x: 280 * u, y: (y + 110) * u), controlPoint1: NSPoint(x: 744 * u, y: (y + 10) * u), controlPoint2: NSPoint(x: 280 * u, y: (y + 10) * u))
        NSColor.white.withAlphaComponent([0.72, 0.84, 0.96][i]).setFill()
        body.fill()
    }
    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: 280 * u, y: 640 * u, width: 464 * u, height: 150 * u)).fill()
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
}
