// Demo mode: runs Shoebox against a made-up iPhone and drive, for screenshots and the README video.
//
//   SHOEBOX_DEMO=<folder>   use <folder>/Demo iPhone as the phone and <folder>/Demo Drive as the destination
//   SHOEBOX_DEMO_TOUR=1     also click through import → organize by itself, then quit
//   SHOEBOX_DEMO_FRAMES=<d> while touring, save pictures of Shoebox's own window into <d> (no screen recording:
//                           only this window is drawn, so nothing else on the screen can appear)
//
// scripts/demo/make-demo.sh creates the folder (drawn sample pictures, no real photos) and records the tour.
// In demo mode the app never opens a real iPhone and never lists your real disks.

import AppKit
import ImageIO

enum Demo {
    static let folder: URL? = ProcessInfo.processInfo.environment["SHOEBOX_DEMO"].map { URL(fileURLWithPath: $0) }
    static var isOn: Bool { folder != nil }
    static var tour: Bool { ProcessInfo.processInfo.environment["SHOEBOX_DEMO_TOUR"] == "1" }
}

/// A file in the demo phone folder, standing in for a photo on an iPhone.
final class DemoAsset: PhoneAsset {
    let url: URL
    let assetName: String
    let assetSize: Int64
    let assetDate: Date?

    init(url: URL) {
        self.url = url
        assetName = url.lastPathComponent
        assetSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        assetDate = DemoAsset.dateTaken(url)
    }

    static func dateTaken(_ url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let s = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String else {
            return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        let f = DateFormatter(); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)
    }

    func thumbnailData(_ done: @escaping (Data?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let src = CGImageSourceCreateWithURL(self.url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: 320,
                                                                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
            else { return done(nil) }
            done(NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [:]))
        }
    }

    /// Copies the file with a short, visible progress, like a real phone transfer.
    func download(to dir: URL, as name: String, _ done: @escaping (String?, Error?) -> Void) -> Progress? {
        let p = Progress(totalUnitCount: 10)
        func step(_ i: Int64) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                p.completedUnitCount = i
                if i < 10 { return step(i + 1) }
                do {
                    let dst = dir.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: dst)
                    try FileManager.default.copyItem(at: self.url, to: dst)
                    done(name, nil)
                } catch { done(nil, error) }
            }
        }
        step(1)
        return p
    }
}

extension PhoneService {
    func startDemo(_ phoneFolder: URL) {
        deviceName = "Demo iPhone"
        let urls = (try? FileManager.default.contentsOfDirectory(at: phoneFolder, includingPropertiesForKeys: [.fileSizeKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        files = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.map(DemoAsset.init)
        state = .ready
    }
}

/// Clicks through the app by itself: browse → import the new photos → organize → quit.
final class DemoTour {
    let model: AppModel
    init(model: AppModel) { self.model = model }

    private var window: NSWindow?
    private var frame = 0
    private let framesDir = ProcessInfo.processInfo.environment["SHOEBOX_DEMO_FRAMES"].map { URL(fileURLWithPath: $0) }
    private let writer = DispatchQueue(label: "demo-frames")

    func run() {
        window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 })
        if let w = window { w.setContentSize(NSSize(width: 1200, height: 750)); w.center() }
        if framesDir != nil { capture() }
        model.mode = .phone
        model.filter = .all
        after(3.5) { self.model.filter = .new }
        after(6.5) { self.model.filter = .all; self.model.importAllNew() }
        after(7.5) { self.wait({ self.model.job?.finished ?? true }) { self.organizeStep() } }
    }

    private func organizeStep() {
        after(2.5) { self.model.mode = .organize }
        after(4.5) { self.model.organize.scan() }
        after(5.5) {
            self.wait({ self.model.organize.phase == .ready }) {
                self.after(4) { self.model.organize.organize() }
                self.after(5) {
                    self.wait({ if case .finished = self.model.organize.phase { return true } else { return false } }) {
                        self.after(4) { self.finish() }
                    }
                }
            }
        }
    }

    private func finish() {
        if let dir = Demo.folder { try? Data().write(to: dir.appendingPathComponent("tour-done")) }
        after(0.5) { NSApp.terminate(nil) }
    }

    /// Saves a picture of Shoebox's own window ~12 times a second. Only this window is captured
    /// (CGWindowListCreateImage with one window id), and see-through materials are switched to their
    /// solid look first, so nothing behind the window can show through.
    private func capture() {
        guard let dir = framesDir, let w = window else { return }
        if let v = w.contentView?.superview { Self.solidify(v) }
        if let img = Self.grab(windowNumber: w.windowNumber) {
            let url = dir.appendingPathComponent(String(format: "%05d.png", frame))
            frame += 1
            writer.async { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url) }
        }
        after(1.0 / 12) { self.capture() }
    }

    private static func solidify(_ v: NSView) {
        // Only materials that blur what's behind the window (the desktop); in-window ones only blur Shoebox itself.
        if let fx = v as? NSVisualEffectView, fx.blendingMode == .behindWindow, fx.state != .inactive { fx.state = .inactive }
        v.subviews.forEach(solidify)
    }

    // CGWindowListCreateImage is hidden from the SDK in favour of ScreenCaptureKit, which would need the
    // Screen Recording permission. For the app's own window the old call needs no permission.
    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static let createImage: CreateImage? = {
        guard let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let sym = dlsym(h, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: CreateImage.self)
    }()
    private static func grab(windowNumber: Int) -> CGImage? {
        // optionIncludingWindow (8), boundsIgnoreFraming (1): just this window, without its shadow.
        createImage?(.null, 8, UInt32(windowNumber), 1)?.takeRetainedValue()
    }

    private func after(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
    private func wait(_ cond: @escaping () -> Bool, then f: @escaping () -> Void) {
        if cond() { return f() }
        after(0.25) { self.wait(cond, then: f) }
    }
}
