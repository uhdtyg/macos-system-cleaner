// Draws the app icon. Usage: MakeIcon <folder.iconset>
import AppKit
let out = CommandLine.arguments[1]
func c(_ h: Int) -> NSColor { NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
for (size, name) in [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"), (128, "128x128"), (256, "128x128@2x"), (256, "256x256"), (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")] {
    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    let k = CGFloat(size) / 1024, mid = NSPoint(x: 512 * k, y: 512 * k)
    c(0x0B0D10).setFill(); NSBezierPath(roundedRect: NSRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k), xRadius: 185 * k, yRadius: 185 * k).fill()
    for (radius, share, colour) in [(310, 0.73, 0xFFBC57), (232, 0.30, 0x45D48F), (154, 0.90, 0xFF7A6E)] as [(CGFloat, CGFloat, Int)] {
        for (part, col) in [(1.0, 0x262C34), (share, colour)] as [(CGFloat, Int)] {
            let p = NSBezierPath(); p.lineWidth = 56 * k
            p.appendArc(withCenter: mid, radius: radius * k, startAngle: 90, endAngle: 90 - 359.9 * part, clockwise: true); c(col).setStroke(); p.stroke()
        }
    }
    c(0xF4F6F8).setFill(); NSBezierPath(ovalIn: NSRect(x: (512 - 88) * k, y: (512 - 88) * k, width: 176 * k, height: 176 * k)).fill()
    try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
