// Draws the app icon as a 1024x1024 PNG on Apple's macOS icon grid (824pt rounded square, soft shadow).
// Usage: swift tools/make-icon.swift out.png
// Design: two photo prints sliding down into a tray, with a check showing they're safely imported.
// The midnight-blue base reads well in both the light and dark Dock.
import AppKit

let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }
func gradient(_ colors: [CGColor], _ locs: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locs)!
}
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }

// 1. Base squircle with drop shadow.
let base = CGRect(x: 100, y: 100, width: 824, height: 824)
let basePath = rounded(base, 186)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0, 0, 0, 0.35))
ctx.addPath(basePath); ctx.setFillColor(rgb(20, 28, 54)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(basePath); ctx.clip()
ctx.drawLinearGradient(gradient([rgb(52, 70, 128), rgb(24, 32, 66), rgb(12, 16, 36)], [0, 0.55, 1]),
                       start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
ctx.drawRadialGradient(gradient([rgb(120, 150, 255, 0.35), rgb(120, 150, 255, 0)]),
                       startCenter: CGPoint(x: 512, y: 860), startRadius: 0, endCenter: CGPoint(x: 512, y: 860), endRadius: 520, options: [])
ctx.restoreGState()
ctx.addPath(rounded(base.insetBy(dx: 1.5, dy: 1.5), 185)); ctx.setStrokeColor(rgb(255, 255, 255, 0.12)); ctx.setLineWidth(3); ctx.strokePath()

// 2. A photo print: white border, landscape inside (sky, sun, hills).
func photo(center: CGPoint, size: CGSize, angle: CGFloat, dim: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y); ctx.rotate(by: angle * .pi / 180)
    let r = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0, 0, 0, 0.45))
    ctx.addPath(rounded(r, 34)); ctx.setFillColor(rgb(250, 250, 252)); ctx.fillPath()
    ctx.setShadow(offset: .zero, blur: 0, color: nil)
    let inner = r.insetBy(dx: 26, dy: 26)
    ctx.addPath(rounded(inner, 16)); ctx.clip()
    ctx.drawLinearGradient(gradient([rgb(255, 160, 90), rgb(255, 110, 120), rgb(120, 90, 200)], [0, 0.45, 1]),
                           start: CGPoint(x: 0, y: inner.minY), end: CGPoint(x: 0, y: inner.maxY), options: [])
    ctx.setFillColor(rgb(255, 236, 170)); ctx.fillEllipse(in: CGRect(x: inner.maxX - 120, y: inner.maxY - 120, width: 70, height: 70))
    let hills = CGMutablePath()
    hills.move(to: CGPoint(x: inner.minX, y: inner.minY + inner.height * 0.38))
    hills.addCurve(to: CGPoint(x: inner.midX + 10, y: inner.minY + inner.height * 0.30),
                   control1: CGPoint(x: inner.minX + inner.width * 0.2, y: inner.minY + inner.height * 0.62),
                   control2: CGPoint(x: inner.midX - 40, y: inner.minY + inner.height * 0.52))
    hills.addCurve(to: CGPoint(x: inner.maxX, y: inner.minY + inner.height * 0.45),
                   control1: CGPoint(x: inner.midX + 80, y: inner.minY + inner.height * 0.12),
                   control2: CGPoint(x: inner.maxX - 80, y: inner.minY + inner.height * 0.5))
    hills.addLine(to: CGPoint(x: inner.maxX, y: inner.minY)); hills.addLine(to: CGPoint(x: inner.minX, y: inner.minY)); hills.closeSubpath()
    ctx.addPath(hills); ctx.setFillColor(rgb(40, 52, 98)); ctx.fillPath()
    if dim > 0 { ctx.setFillColor(rgb(10, 14, 30, dim)); ctx.fill(r) }
    ctx.restoreGState()
}
photo(center: CGPoint(x: 470, y: 600), size: CGSize(width: 400, height: 320), angle: 9, dim: 0.35)
photo(center: CGPoint(x: 530, y: 560), size: CGSize(width: 420, height: 336), angle: -5, dim: 0)

// 3. Tray (the destination drive) along the bottom.
let tray = CGRect(x: 230, y: 210, width: 564, height: 120)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: rgb(0, 0, 0, 0.4))
ctx.addPath(rounded(tray, 40)); ctx.setFillColor(rgb(200, 208, 230)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState(); ctx.addPath(rounded(tray, 40)); ctx.clip()
ctx.drawLinearGradient(gradient([rgb(236, 240, 250), rgb(186, 196, 222)]),
                       start: CGPoint(x: 0, y: tray.maxY), end: CGPoint(x: 0, y: tray.minY), options: [])
ctx.restoreGState()
ctx.addPath(rounded(CGRect(x: 290, y: 258, width: 300, height: 22), 11)); ctx.setFillColor(rgb(120, 132, 170, 0.55)); ctx.fillPath()

// 4. Green check badge on the tray.
let badge = CGRect(x: 640, y: 196, width: 170, height: 170)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18, color: rgb(0, 0, 0, 0.45))
ctx.setFillColor(rgb(255, 255, 255)); ctx.fillEllipse(in: badge)
ctx.restoreGState()
let disc = badge.insetBy(dx: 12, dy: 12)
ctx.saveGState(); ctx.addEllipse(in: disc); ctx.clip()
ctx.drawLinearGradient(gradient([rgb(80, 220, 120), rgb(30, 170, 80)]), start: CGPoint(x: 0, y: disc.maxY), end: CGPoint(x: 0, y: disc.minY), options: [])
ctx.restoreGState()
let check = CGMutablePath()
check.move(to: CGPoint(x: disc.minX + 40, y: disc.midY + 2))
check.addLine(to: CGPoint(x: disc.minX + 64, y: disc.midY - 24))
check.addLine(to: CGPoint(x: disc.maxX - 36, y: disc.midY + 28))
ctx.addPath(check); ctx.setStrokeColor(rgb(255, 255, 255)); ctx.setLineWidth(17); ctx.setLineCap(.round); ctx.setLineJoin(.round); ctx.strokePath()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
