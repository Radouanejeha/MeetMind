// Renders the MeetMind AI app icon into an .appiconset. Usage: swift scripts/make_icon.swift <appiconset dir>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px), inset = s * 0.1, rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.12, green: 0.16, blue: 0.42, alpha: 1), NSColor(red: 0.29, green: 0.42, blue: 0.90, alpha: 1)])!
        .draw(in: path, angle: 60)
    // Bar chart motif
    let bars: [CGFloat] = [0.32, 0.5, 0.42, 0.68]
    let barW = rect.width * 0.11, gap = rect.width * 0.06
    let startX = rect.midX - (CGFloat(bars.count) * barW + CGFloat(bars.count - 1) * gap) / 2
    for (i, h) in bars.enumerated() {
        let r = NSRect(x: startX + CGFloat(i) * (barW + gap), y: rect.minY + rect.height * 0.2, width: barW, height: rect.height * h)
        NSColor.white.withAlphaComponent(i == bars.count - 1 ? 1 : 0.55).setFill()
        NSBezierPath(roundedRect: r, xRadius: barW * 0.3, yRadius: barW * 0.3).fill()
    }
    // Spark
    let c = NSPoint(x: rect.maxX - rect.width * 0.2, y: rect.maxY - rect.height * 0.2), r = rect.width * 0.09
    let spark = NSBezierPath()
    for k in 0..<8 {
        let a = CGFloat(k) * .pi / 4 + .pi / 2, rad = k % 2 == 0 ? r : r * 0.3
        let p = NSPoint(x: c.x + cos(a) * rad, y: c.y + sin(a) * rad)
        k == 0 ? spark.move(to: p) : spark.line(to: p)
    }
    spark.close(); NSColor(red: 1, green: 0.82, blue: 0.4, alpha: 1).setFill(); spark.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
var images: [[String: String]] = []
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(size)x\(size)@\(scale)x.png"
        try! render(size * scale).write(to: out.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
    }
}
let json: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try! JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]).write(to: out.appendingPathComponent("Contents.json"))
print("icon written")
