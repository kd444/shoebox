import Foundation
import ImageCaptureCore
import AppKit

// MARK: - Shared helpers

func itemKey(_ name: String, _ size: Int64) -> String { "\(name.uppercased())|\(size)" }

let mediaExts: Set<String> = ["HEIC", "HEIF", "JPG", "JPEG", "PNG", "GIF", "TIF", "TIFF", "DNG", "RAW",
                              "ARW", "CR2", "CR3", "NEF", "NRW", "ORF", "RW2", "RAF", "SRW", "PEF", "AVIF", "JXL",
                              "MOV", "MP4", "M4V", "AVI", "3GP", "MTS", "M2TS", "MKV", "WEBM", "AAE", "WEBP"]
let videoExts: Set<String> = ["MOV", "MP4", "M4V", "AVI", "3GP", "MTS", "M2TS", "MKV", "WEBM"]

func human(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

let duplicatesFolderName = "Duplicates (Shoebox)"
let skipDirNames: Set<String> = ["System Volume Information", "$RECYCLE.BIN", "RECYCLER", duplicatesFolderName, "Duplicates (iPhone Importer)",
                                  // developer folders: huge, never hold phone photos
                                  "node_modules", "venv", "site-packages", "__pycache__", "Pods", "DerivedData", "bower_components"]
let skipDirExts: Set<String> = ["app", "photoslibrary", "framework", "bundle", "xcodeproj", "xcassets", "pkg", "plugin", "kext"]

// MARK: - Drive index (cached, incremental)
//
// The cache stores, per folder: its modification time, the media files in it, and its
// subfolders. On rescan a folder is only re-read if its modification time changed
// (adding, moving or deleting a file updates it), so large unchanged archives cost one
// stat() per folder instead of one per file.

struct FileEntry: Codable { var n: String; var s: Int64 }
struct DirEntry: Codable { var m: Double; var f: [FileEntry]; var d: [String] }

final class DriveIndexer {
    let root: URL
    init(root: URL) { self.root = root }

    var stateDir: URL { root.appendingPathComponent(".iphone-import", isDirectory: true) }
    /// Bump the version whenever what gets indexed changes (e.g. new file types), so old caches are ignored.
    var cacheURL: URL { stateDir.appendingPathComponent("index-v2.json") }

    func loadCache() -> [String: DirEntry] {
        guard let data = try? Data(contentsOf: cacheURL),
              let c = try? JSONDecoder().decode([String: DirEntry].self, from: data) else { return [:] }
        return c
    }

    /// key -> relative paths, from the cache only (instant, may be slightly stale).
    func mapFromCache(_ cache: [String: DirEntry]) -> [String: [String]] {
        var out = [String: [String]]()
        for (rel, e) in cache {
            for f in e.f { out[itemKey(f.n, f.s), default: []].append(rel.isEmpty ? f.n : "\(rel)/\(f.n)") }
        }
        return out
    }

    /// Full incremental scan. Calls progress(foldersChecked, mediaFiles) periodically.
    func scan(progress: (Int, Int) -> Void) -> [String: [String]] {
        let old = loadCache()
        var fresh = [String: DirEntry]()
        var out = [String: [String]]()
        var stack = [""]
        var dirs = 0, files = 0
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]
        while let rel = stack.popLast() {
            let url = rel.isEmpty ? root : root.appendingPathComponent(rel, isDirectory: true)
            var st = stat()
            guard lstat(url.path, &st) == 0 else { continue }
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
            var entry: DirEntry
            // exFAT reports no timestamp (0) for the volume root, so always re-read the top level
            // and any folder without a usable timestamp; other folders are reused if unchanged.
            if let c = old[rel], c.m == mtime, mtime > 0, !rel.isEmpty {
                entry = c
            } else {
                guard let kids = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                             options: [.skipsHiddenFiles]) else { continue }
                entry = DirEntry(m: mtime, f: [], d: [])
                for k in kids {
                    guard let v = try? k.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true else { continue }
                    let name = k.lastPathComponent
                    if v.isDirectory == true {
                        if !skipDirNames.contains(name) && !skipDirExts.contains(k.pathExtension.lowercased()) { entry.d.append(name) }
                    } else if mediaExts.contains(k.pathExtension.uppercased()), let s = v.fileSize {
                        entry.f.append(FileEntry(n: name, s: Int64(s)))
                    }
                }
            }
            fresh[rel] = entry
            for f in entry.f {
                out[itemKey(f.n, f.s), default: []].append(rel.isEmpty ? f.n : "\(rel)/\(f.n)")
                files += 1
            }
            for d in entry.d { stack.append(rel.isEmpty ? d : "\(rel)/\(d)") }
            dirs += 1
            if dirs % 20 == 0 { progress(dirs, files) }
        }
        progress(dirs, files)
        if let data = try? JSONEncoder().encode(fresh) {
            try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
        return out
    }
}

// MARK: - Ledger: permanent record of everything this app imported

final class Ledger {
    let file: URL
    init(root: URL) { file = root.appendingPathComponent(".iphone-import/ledger.tsv") }

    func load() -> [String: String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [:] }
        var out = [String: String]()
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        lines.removeLast()   // whatever follows the last newline is empty, or a line cut off by a crash
        for line in lines where !line.hasPrefix("#") && !line.isEmpty {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 3 { out[String(parts[0])] = String(parts[2]) }
        }
        return out
    }

    func append(key: String, relPath: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: file.path) {
            try "# key\timported_at\tpath_at_import\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let h = try FileHandle(forWritingTo: file)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: Data("\(key)\t\(ISO8601DateFormatter().string(from: Date()))\t\(relPath)\n".utf8))
    }
}

// MARK: - Phone (ImageCaptureCore)

enum PhoneState: Equatable {
    case searching, connecting, reading(Int), ready, locked, failed(String)
    var label: String {
        switch self {
        case .searching: return "Connect your iPhone with a cable"
        case .connecting: return "Connecting…"
        case .reading(let p): return "Reading photo list… \(p)%"
        case .ready: return "Connected"
        case .locked: return "Unlock your iPhone"
        case .failed(let m): return m
        }
    }
}

/// A photo or video on the phone. ICCameraFile in real use; DemoAsset in demo mode.
protocol PhoneAsset: AnyObject {
    var assetName: String { get }
    var assetSize: Int64 { get }
    var assetDate: Date? { get }
    func thumbnailData(_ done: @escaping (Data?) -> Void)
    @discardableResult func download(to dir: URL, as name: String, _ done: @escaping (String?, Error?) -> Void) -> Progress?
}

extension ICCameraFile: PhoneAsset {
    var assetName: String { name ?? "Untitled" }
    var assetSize: Int64 { Int64(fileSize) }
    var assetDate: Date? { creationDate ?? exifCreationDate }
    func thumbnailData(_ done: @escaping (Data?) -> Void) { requestThumbnailData(options: nil) { d, _ in done(d) } }
    func download(to dir: URL, as name: String, _ done: @escaping (String?, Error?) -> Void) -> Progress? {
        requestDownload(options: [.downloadsDirectoryURL: dir, .saveAsFilename: name, .overwrite: true]) { s, e in done(s, e) }
    }
}

final class PhoneService: NSObject, ObservableObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    @Published var state: PhoneState = .searching
    @Published var deviceName: String?
    @Published var files: [PhoneAsset] = []
    private let browser = ICDeviceBrowser()
    private(set) var camera: ICCameraDevice?

    func start() {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
    }

    func reconnect() {
        if let c = camera { c.requestCloseSession(); camera = nil }
        files = []; state = .searching
        for d in browser.devices ?? [] { deviceBrowser(browser, didAdd: d, moreComing: false) }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard camera == nil, let cam = device as? ICCameraDevice else { return }
        camera = cam
        cam.delegate = self
        deviceName = cam.name
        state = .connecting
        // Without this, iOS hands over JPEG copies of HEIC photos and H.264 copies of HEVC videos.
        cam.mediaPresentation = .originalAssets
        cam.requestOpenSession()
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if device == camera { camera = nil; files = []; deviceName = nil; state = .searching }
    }
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error { state = .failed("Couldn't open iPhone: \(error.localizedDescription)") }
        else { (device as? ICCameraDevice)?.mediaPresentation = .originalAssets; state = .reading(0) }
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    func didRemove(_ device: ICDevice) {
        if device == camera { camera = nil; files = []; deviceName = nil; state = .searching }
    }
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        files = (device.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        state = .ready
    }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        if state == .ready {
            files = (camera.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        } else {
            state = .reading(Int(camera.contentCatalogPercentCompleted))
        }
    }
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        if state == .ready { files = (camera.mediaFiles ?? []).compactMap { $0 as? ICCameraFile } }
    }
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        if state == .locked { state = .connecting; (device as? ICCameraDevice)?.requestOpenSession() }
    }
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) { state = .locked }
}

// MARK: - Thumbnails

final class Thumbnails {
    static let shared = Thumbnails()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.countLimit = 3000; cache.totalCostLimit = 200_000_000 }   // ~200 MB of decoded pixels
    func purge() { cache.removeAllObjects() }

    func cached(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }

    func load(_ file: PhoneAsset, key: String) async -> NSImage? {
        if let img = cached(key) { return img }
        return await withCheckedContinuation { cont in
            file.thumbnailData { data in
                let img = data.flatMap { NSImage(data: $0) }
                if let img { self.cache.setObject(img, forKey: key as NSString, cost: imageCost(img)) }
                cont.resume(returning: img)
            }
        }
    }
}

/// Approximate memory an image takes once drawn (pixels × 4 bytes).
func imageCost(_ img: NSImage) -> Int {
    let px = img.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
    return max(px, Int(img.size.width * img.size.height)) * 4
}
