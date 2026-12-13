// iphone-import: copy only the iPhone photos/videos that aren't already
// somewhere on the destination drive, no matter which folder they were moved to.
//
// "Already imported" = the same file name + byte size exists anywhere on the
// drive, OR it's recorded in the drive's ledger (<drive>/.iphone-import/ledger.tsv).
// The ledger remembers imports even if you later delete or rename files.

import Foundation
import ImageCaptureCore

// MARK: - Options

struct Options {
    var command = ""
    var drive = ""
    var dest = "iPhone Imports"
    var dryRun = false
    var limit = Int.max
    var showNew = 0
}

func usage() -> Never {
    print("""
    usage:
      iphone-import status --drive <volume>          show how many phone items are new
      iphone-import import --drive <volume> [--dest <folder>] [--dry-run] [--limit N]
      iphone-import scan   --drive <volume>          index the drive only (no phone needed)

    --drive   the external drive, e.g. "/Volumes/MyDrive"
    --dest    folder on the drive for new imports (default "iPhone Imports");
              files go into <dest>/YYYY/YYYY-MM/
    --dry-run list what would be imported, copy nothing
    --limit   import at most N files this run
    --show N  (status) print the first N new files
    """)
    exit(2)
}

func parseArgs() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    guard !args.isEmpty else { usage() }
    o.command = args.removeFirst()
    while !args.isEmpty {
        let a = args.removeFirst()
        func val() -> String { guard !args.isEmpty else { usage() }; return args.removeFirst() }
        switch a {
        case "--drive": o.drive = val()
        case "--dest": o.dest = val()
        case "--dry-run": o.dryRun = true
        case "--limit": guard let n = Int(val()) else { usage() }; o.limit = n
        case "--show": guard let n = Int(val()) else { usage() }; o.showNew = n
        default: usage()
        }
    }
    guard ["status", "import", "scan"].contains(o.command), !o.drive.isEmpty else { usage() }
    o.drive = (o.drive as NSString).standardizingPath
    return o
}

// MARK: - Drive index

func key(name: String, size: Int64) -> String { "\(name.uppercased())|\(size)" }

let mediaExts: Set<String> = ["HEIC", "HEIF", "JPG", "JPEG", "PNG", "GIF", "TIF", "TIFF", "DNG", "RAW",
                              "MOV", "MP4", "M4V", "AVI", "3GP", "AAE", "WEBP"]

final class Ledger {
    let dir: URL
    let file: URL
    private var handle: FileHandle?

    init(drive: String) {
        dir = URL(fileURLWithPath: drive).appendingPathComponent(".iphone-import", isDirectory: true)
        file = dir.appendingPathComponent("ledger.tsv")
    }

    var tmpDir: URL { dir.appendingPathComponent("tmp", isDirectory: true) }

    func load() -> Set<String> {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        var keys = Set<String>()
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            if let k = line.split(separator: "\t").first { keys.insert(String(k)) }
        }
        return keys
    }

    func append(key: String, relPath: String) throws {
        if handle == nil {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                try "# key\timported_at\tpath_at_import\n".write(to: file, atomically: true, encoding: .utf8)
            }
            handle = try FileHandle(forWritingTo: file)
            try handle!.seekToEnd()
        }
        let line = "\(key)\t\(ISO8601DateFormatter().string(from: Date()))\t\(relPath)\n"
        try handle!.write(contentsOf: Data(line.utf8))
        try handle!.synchronize()
    }
}

/// Every media file anywhere on the drive (skipping hidden/system folders), keyed by name+size.
func scanDrive(_ drive: String) -> (keys: Set<String>, count: Int, bytes: Int64, stems: [String: [Date]]) {
    var keys = Set<String>()
    var stems = [String: [Date]]()
    var count = 0
    var bytes: Int64 = 0
    let root = URL(fileURLWithPath: drive)
    let props: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: props,
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                  errorHandler: { _, _ in true }) else { return (keys, 0, 0, [:]) }
    for case let url as URL in en {
        guard mediaExts.contains(url.pathExtension.uppercased()),
              let v = try? url.resourceValues(forKeys: Set(props)), v.isRegularFile == true,
              let size = v.fileSize else { continue }
        keys.insert(key(name: url.lastPathComponent, size: Int64(size)))
        if let m = v.contentModificationDate { stems[url.deletingPathExtension().lastPathComponent.uppercased(), default: []].append(m) }
        count += 1
        bytes += Int64(size)
    }
    return (keys, count, bytes, stems)
}

/// Imported before as a converted copy (IMG_1234.JPG for IMG_1234.HEIC): same name, same moment.
func hasConvertedCopy(_ f: ICCameraFile, _ stems: [String: [Date]]) -> Bool {
    guard let d = f.creationDate, let name = f.name else { return false }
    let stem = (name as NSString).deletingPathExtension.uppercased()
    return stems[stem]?.contains { abs($0.timeIntervalSince(d)) < 90 } ?? false
}

func human(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

// MARK: - Phone

final class Phone: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    let browser = ICDeviceBrowser()
    var camera: ICCameraDevice?
    var onReady: ((ICCameraDevice) -> Void)?
    var lastPct = -1

    func start(_ ready: @escaping (ICCameraDevice) -> Void) {
        onReady = ready
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if self?.camera == nil {
                fail("No iPhone found. Plug it in, unlock it, and tap Trust.")
            }
        }
    }

    // Browser
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard camera == nil, let cam = device as? ICCameraDevice else { return }
        camera = cam
        cam.delegate = self
        log("Found \(cam.name ?? "device"). Opening session…")
        cam.mediaPresentation = .originalAssets   // originals, not JPEG / H.264 conversions
        cam.requestOpenSession()
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if device == camera { fail("iPhone disconnected.") }
    }

    // Device
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error { fail("Could not open the iPhone: \(error.localizedDescription). Is it unlocked?") }
        (device as? ICCameraDevice)?.mediaPresentation = .originalAssets
        log("Reading the phone's photo list (this can take a minute for large libraries)…")
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    func didRemove(_ device: ICDevice) { fail("iPhone disconnected.") }
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) { onReady?(device); onReady = nil }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        let pct = Int(camera.contentCatalogPercentCompleted)
        if pct / 10 != lastPct / 10 { lastPct = pct; log("  catalog \(pct)%") }
    }
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        log("The iPhone is locked. Unlock it to continue.")
    }
}

func log(_ s: String) { print(s); fflush(stdout) }
func fail(_ s: String) -> Never { FileHandle.standardError.write(Data("error: \(s)\n".utf8)); exit(1) }

// MARK: - Import

final class Importer {
    let opts: Options
    let ledger: Ledger
    var queue: [ICCameraFile]
    let total: Int
    var done = 0, failed = 0
    var bytesDone: Int64 = 0
    let started = Date()
    let monthFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy/yyyy-MM"; return f }()

    init(opts: Options, ledger: Ledger, files: [ICCameraFile]) {
        self.opts = opts; self.ledger = ledger; self.queue = files; self.total = files.count
    }

    func run() {
        do { try FileManager.default.createDirectory(at: ledger.tmpDir, withIntermediateDirectories: true) }
        catch { fail("Can't write to the drive: \(error.localizedDescription)") }
        next()
    }

    func next() {
        guard !queue.isEmpty else { finish() }
        let f = queue.removeFirst()
        let name = f.name ?? "unnamed"
        let opts: [ICDownloadOption: Any] = [.downloadsDirectoryURL: ledger.tmpDir,
                                             .saveAsFilename: name,
                                             .overwrite: true]
        f.requestDownload(options: opts) { saved, error in
            DispatchQueue.main.async { self.downloaded(f, savedName: saved, error: error) }
        }
    }

    func downloaded(_ f: ICCameraFile, savedName: String?, error: Error?) {
        let name = f.name ?? "unnamed"
        let tmp = ledger.tmpDir.appendingPathComponent(savedName ?? name)
        defer { next() }
        if let error {
            failed += 1; log("  ✗ \(name): \(error.localizedDescription)"); return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int64) ?? -1
        guard size == Int64(f.fileSize) else {
            failed += 1; try? FileManager.default.removeItem(at: tmp)
            log("  ✗ \(name): size mismatch (\(size) vs \(f.fileSize)), will retry next run"); return
        }
        let date = f.creationDate ?? f.exifCreationDate ?? Date()
        let rel = "\(opts.dest)/\(monthFmt.string(from: date))"
        let dir = URL(fileURLWithPath: opts.drive).appendingPathComponent(rel, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var target = dir.appendingPathComponent(name)
            var n = 1
            while FileManager.default.fileExists(atPath: target.path) {   // different file, same name
                let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                target = dir.appendingPathComponent("\(base)_\(n).\(ext)"); n += 1
            }
            try FileManager.default.moveItem(at: tmp, to: target)
            try? FileManager.default.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: target.path)
            try ledger.append(key: key(name: name, size: Int64(f.fileSize)),
                              relPath: "\(rel)/\(target.lastPathComponent)")
        } catch {
            failed += 1; log("  ✗ \(name): \(error.localizedDescription)"); return
        }
        done += 1
        bytesDone += Int64(f.fileSize)
        if done % 25 == 0 || done == total {
            let rate = Double(bytesDone) / max(Date().timeIntervalSince(started), 1)
            log("  [\(done + failed)/\(total)] \(human(bytesDone)) copied, \(human(Int64(rate)))/s")
        }
    }

    func finish() -> Never {
        try? FileManager.default.removeItem(at: ledger.tmpDir)
        log("\nDone. Imported \(done) file(s), \(human(bytesDone)). Failed: \(failed).")
        if failed > 0 { log("Run the same command again to retry the failed ones.") }
        exit(failed > 0 ? 1 : 0)
    }
}

// MARK: - Main

let opts = parseArgs()
guard FileManager.default.fileExists(atPath: opts.drive) else { fail("Drive not found: \(opts.drive)") }

let ledger = Ledger(drive: opts.drive)
log("Indexing \(opts.drive)…")
let scan = scanDrive(opts.drive)
let ledgerKeys = ledger.load()
let known = scan.keys.union(ledgerKeys)
log("  \(scan.count) media files on drive (\(human(scan.bytes))), \(ledgerKeys.count) in ledger")

if opts.command == "scan" { exit(0) }

let phone = Phone()
phone.start { cam in
    let files = (cam.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
    let fresh = files.filter { !known.contains(key(name: $0.name ?? "", size: Int64($0.fileSize))) && !hasConvertedCopy($0, scan.stems) }
        .sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
    let newBytes = fresh.reduce(Int64(0)) { $0 + Int64($1.fileSize) }
    log("\nPhone: \(files.count) items. Already on drive: \(files.count - fresh.count). New: \(fresh.count) (\(human(newBytes))).")

    if opts.command == "status" || opts.dryRun {
        let n = opts.dryRun ? fresh.count : opts.showNew
        for f in fresh.prefix(n) { log("  new: \(f.name ?? "?")  \(human(Int64(f.fileSize)))  \(f.creationDate.map { "\($0)" } ?? "")") }
        exit(0)
    }
    guard !fresh.isEmpty else { log("Nothing new to import."); exit(0) }
    let batch = Array(fresh.prefix(opts.limit))
    log("Importing \(batch.count) file(s) into \(opts.drive)/\(opts.dest)/YYYY/YYYY-MM …")
    let importer = Importer(opts: opts, ledger: ledger, files: batch)
    objc_setAssociatedObject(phone, "importer", importer, .OBJC_ASSOCIATION_RETAIN)
    importer.run()
}

signal(SIGINT) { _ in
    print("\nStopped. Everything copied so far is recorded; run again to continue.")
    exit(130)
}
RunLoop.main.run()
