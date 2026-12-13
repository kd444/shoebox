// Draws the made-up photos for demo mode: painted landscapes with fake dates and places.
// Usage: swift make-assets.swift <demo folder>   (creates "Demo iPhone" and "Demo Drive" inside)
import AppKit
import ImageIO
import UniformTypeIdentifiers

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let phone = out.appendingPathComponent("Demo iPhone"), drive = out.appendingPathComponent("Demo Drive")
let fm = FileManager.default
try? fm.removeItem(at: out)
for d in [phone, drive] { try! fm.createDirectory(at: d, withIntermediateDirectories: true) }

struct Place { let name: String; let lat, lon: Double; let sky: (NSColor, NSColor); let hills: [NSColor]; let sun: NSColor }
func c(_ h: Int) -> NSColor { NSColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
let tokyo = Place(name: "Tokyo", lat: 35.6762, lon: 139.6503, sky: (c(0xF9C5D1), c(0xFDF0E7)), hills: [c(0xE38FA6), c(0xB85C7A), c(0x6E3A5E)], sun: c(0xFFFFFF))
let yosemite = Place(name: "Yosemite", lat: 37.7456, lon: -119.5936, sky: (c(0x6FB7E9), c(0xD6EEF8)), hills: [c(0x9BB7A8), c(0x4F7F63), c(0x2B4A3A)], sun: c(0xFFF4C2))
let paris = Place(name: "Paris", lat: 48.8606, lon: 2.3376, sky: (c(0xF4A86B), c(0xFBE3B5)), hills: [c(0xC98A7E), c(0x8E5A6B), c(0x4B3450)], sun: c(0xFFE9A8))
let bigsur = Place(name: "Big Sur", lat: 36.2704, lon: -121.8081, sky: (c(0x8AD0E6), c(0xEAF7FB)), hills: [c(0x3FA7B5), c(0x9C8F6A), c(0x5E6B45)], sun: c(0xFFFBE0))
let home = Place(name: "San Francisco", lat: 37.7694, lon: -122.4862, sky: (c(0xB9C6F2), c(0xF2EEF9)), hills: [c(0xA6B0D8), c(0x6C76B0), c(0x3D4478)], sun: c(0xFFFFFF))

func draw(_ p: Place, seed: Int) -> CGImage {
    let w = 1600, h = 1200
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let sky = CGGradient(colorsSpace: nil, colors: [p.sky.1.cgColor, p.sky.0.cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: h), options: [])
    let s = Double(seed)
    ctx.setFillColor(p.sun.withAlphaComponent(0.9).cgColor)
    let sx = 300 + (seed * 377) % 1000, sy = 760 + (seed * 131) % 260
    ctx.fillEllipse(in: CGRect(x: sx, y: sy, width: 170, height: 170))
    for (i, col) in p.hills.enumerated() {
        let base = 640.0 - Double(i) * 190
        ctx.setFillColor(col.cgColor)
        ctx.move(to: CGPoint(x: 0, y: 0))
        for x in stride(from: 0, through: w, by: 16) {
            let fx = Double(x)
            let y = base + 90 * sin(fx / (260 + Double(i) * 70) + s * 1.7 + Double(i))
                         + 45 * sin(fx / 97 + s * 0.9 + Double(i) * 2.1)
            ctx.addLine(to: CGPoint(x: fx, y: y))
        }
        ctx.addLine(to: CGPoint(x: w, y: 0)); ctx.closePath(); ctx.fillPath()
    }
    return ctx.makeImage()!
}

func drawScreenshot(seed: Int) -> CGImage {
    let w = 1179, h = 2556
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(c(0xF2F2F7).cgColor); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let accents = [c(0x5B5BD6), c(0x34A853), c(0xF29D38)]
    ctx.setFillColor(accents[seed % 3].cgColor); ctx.fill(CGRect(x: 0, y: h - 360, width: w, height: 360))
    for i in 0..<7 {
        ctx.setFillColor(NSColor.white.cgColor)
        let r = CGRect(x: 60, y: h - 560 - i * 290, width: w - 120, height: 240)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 36, cornerHeight: 36, transform: nil)); ctx.fillPath()
        ctx.setFillColor(c(0xD1D1D6).cgColor)
        ctx.fill(CGRect(x: 110, y: Int(r.midY) + 20, width: 520 - (i * 53 + seed * 31) % 260, height: 34))
        ctx.fill(CGRect(x: 110, y: Int(r.midY) - 50, width: 760 - (i * 71 + seed * 17) % 300, height: 26))
    }
    return ctx.makeImage()!
}

let exifFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()
func write(_ img: CGImage, to url: URL, date: Date, place: Place?, screenshot: Bool) {
    let type = screenshot ? UTType.png : UTType.heic
    let dst = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    var props: [String: Any] = [kCGImagePropertyExifDictionary as String: [
        kCGImagePropertyExifDateTimeOriginal as String: exifFmt.string(from: date),
        kCGImagePropertyExifUserComment as String: screenshot ? "Screenshot" : ""]]
    if !screenshot {
        props[kCGImagePropertyTIFFDictionary as String] = [kCGImagePropertyTIFFMake as String: "Apple", kCGImagePropertyTIFFModel as String: "Demo iPhone"]
        props[kCGImageDestinationLossyCompressionQuality as String] = 0.7
    }
    if let p = place {
        props[kCGImagePropertyGPSDictionary as String] = [
            kCGImagePropertyGPSLatitude as String: abs(p.lat), kCGImagePropertyGPSLatitudeRef as String: p.lat >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude as String: abs(p.lon), kCGImagePropertyGPSLongitudeRef as String: p.lon >= 0 ? "E" : "W"]
    }
    CGImageDestinationAddImage(dst, img, props as CFDictionary)
    precondition(CGImageDestinationFinalize(dst))
    try! fm.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
}

func day(_ s: String) -> Date { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f.date(from: s)! }

// (place, first day, count, already on the drive at)
let shoots: [(Place, String, Int, String?)] = [
    (tokyo, "2025-04-03 10:12", 6, "iPhone Imports/2025/2025-04"),
    (yosemite, "2025-07-19 08:40", 6, "iPhone Imports/2025/2025-07"),
    (paris, "2025-10-11 17:05", 5, nil),
    (home, "2026-01-24 12:30", 3, nil),
    (bigsur, "2026-03-14 15:20", 6, nil),
    (home, "2026-05-02 18:45", 3, nil),
]
var n = 101, seed = 1
for (place, start, count, onDrive) in shoots {
    for i in 0..<count {
        let date = day(start).addingTimeInterval(Double(i) * 3700 + Double(i % 2) * 86_400)
        let name = String(format: "IMG_%04d.HEIC", n)
        let url = phone.appendingPathComponent(name)
        write(draw(place, seed: seed), to: url, date: date, place: place, screenshot: false)
        if let rel = onDrive {
            // Half of the Tokyo trip was later moved into the user's own folder: still counts as imported.
            let folder = (place.name == "Tokyo" && i >= 3) ? "Trips/Tokyo" : rel
            let d = drive.appendingPathComponent(folder)
            try! fm.createDirectory(at: d, withIntermediateDirectories: true)
            try! fm.copyItem(at: url, to: d.appendingPathComponent(name))
            try! fm.setAttributes([.modificationDate: date], ofItemAtPath: d.appendingPathComponent(name).path)
        }
        n += 1; seed += 1
    }
}
for i in 0..<3 {
    let date = day("2026-05-0\(4 + i) 09:1\(i)")
    write(drawScreenshot(seed: i), to: phone.appendingPathComponent(String(format: "IMG_%04d.PNG", n)), date: date, place: nil, screenshot: true)
    n += 1
}
try! fm.createDirectory(at: drive.appendingPathComponent("Documents"), withIntermediateDirectories: true)
try! "Sample notes for the Shoebox demo.\n".write(to: drive.appendingPathComponent("Documents/Notes.txt"), atomically: true, encoding: .utf8)
print("Demo phone: \(n - 101) items. Demo drive ready at \(drive.path)")
