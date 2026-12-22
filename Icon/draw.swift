// Draws the app icon: a grid of apps with one cleared away.
// Usage: draw <output.iconset>
import AppKit

let out = URL(filePath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
func gradient(_ a: UInt32, _ b: UInt32) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(a), color(b)] as CFArray, locations: [0, 1])!
}
func sparkle(_ c: CGPoint, _ r: CGFloat) -> CGPath {
    let p = CGMutablePath(), k = r * 0.14
    p.move(to: CGPoint(x: c.x, y: c.y + r))
    p.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y + k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x + k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x - k, y: c.y + k))
    p.closeSubpath()
    return p
}

func draw(_ g: CGContext) { // 1024-point canvas, origin at bottom left
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil)
    g.saveGState()
    g.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0, 0.3))
    g.addPath(body); g.setFillColor(color(0x0E7C86)); g.fillPath()
    g.restoreGState()
    g.saveGState()
    g.addPath(body); g.clip()
    g.drawLinearGradient(gradient(0x2CC5B4, 0x0B5C7A), start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    g.restoreGState()

    let side: CGFloat = 244, low: CGFloat = 244, high: CGFloat = 536
    for origin in [CGPoint(x: low, y: high), CGPoint(x: low, y: low), CGPoint(x: high, y: low)] {
        g.addPath(CGPath(roundedRect: CGRect(origin: origin, size: CGSize(width: side, height: side)), cornerWidth: 62, cornerHeight: 62, transform: nil))
    }
    g.setFillColor(color(0xFFFFFF, 0.94)); g.fillPath()
    g.addPath(sparkle(CGPoint(x: high + side / 2, y: high + side / 2), 136))
    g.setFillColor(color(0xFFD766)); g.fillPath()
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let g = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        g.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        draw(g)
        let png = NSBitmapImageRep(cgImage: g.makeImage()!).representation(using: .png, properties: [:])!
        try! png.write(to: out.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
