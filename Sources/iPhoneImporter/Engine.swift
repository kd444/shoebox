import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// Pure file logic, kept free of UI and ImageCaptureCore so it can be unit-tested.
// Safety rules enforced here:
//   • Imports never overwrite an existing file (a numbered name is used instead).
//   • Duplicate cleanup only moves a copy if it is byte-for-byte identical to the copy being kept.
//   • Files inside protected folders are never moved.
//   • Nothing is deleted: extras go to a review folder or the Trash, and every move can be undone.

// MARK: - Import paths

enum ImportPaths {
    static let unknownDateFolder = "Unknown Date"

    /// Folder (relative to the destination) for a newly imported file.
    static func relativeFolder(for date: Date?, base: String, layout: FolderLayout) -> String {
        if layout == .flat { return base }
        guard let date, date != .distantPast else { return base.isEmpty ? unknownDateFolder : "\(base)/\(unknownDateFolder)" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = layout.rawValue
        let sub = f.string(from: date)
        return base.isEmpty ? sub : "\(base)/\(sub)"
    }

    /// A file URL in `dir` named `name` that doesn't exist yet: name, name_1, name_2…
    static func uniqueTarget(in dir: URL, name: String, fm: FileManager = .default) -> URL {
        var target = dir.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var n = 1
        while fm.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent(ext.isEmpty ? "\(base)_\(n)" : "\(base)_\(n).\(ext)")
            n += 1
        }
        return target
    }
}

// MARK: - Copies saved earlier in a converted format

/// Before the app asked the iPhone for originals, iOS could hand over IMG_1234.JPG for IMG_1234.HEIC
/// (or an H.264 IMG_1234.MOV for an HEVC one). Such a file is the same shot: same name stem, taken at
/// the same moment (the app sets each imported file's date to the date taken).
enum ConvertedCopy {
    static func stem(_ name: String) -> String { (name as NSString).deletingPathExtension.uppercased() }

    /// The first candidate whose date is within `tolerance` seconds of when the phone item was taken.
    static func match(taken: Date, candidates: [(rel: String, modified: Date)], tolerance: TimeInterval = 90) -> String? {
        guard taken != .distantPast else { return nil }
        return candidates.first { abs($0.modified.timeIntervalSince(taken)) < tolerance }?.rel
    }
}

// MARK: - Choosing which duplicate to keep

func topFolder(_ rel: String) -> String {
    guard let i = rel.firstIndex(of: "/") else { return "" }
    return String(rel[..<i])
}

/// The copy that stays. Priority: the user's explicit pick, then a copy in a protected folder,
/// then one in the preferred folder, then the most "organized" (inside a folder, shortest path).
func chooseKeeper(paths: [String], override: String? = nil, preferredFolder: String? = nil,
                  protected: Set<String> = []) -> String {
    precondition(!paths.isEmpty)
    if let o = override, paths.contains(o) { return o }
    if let p = paths.sorted().first(where: { protected.contains(topFolder($0)) }) { return p }
    if let pf = preferredFolder, let p = paths.sorted().first(where: { topFolder($0) == pf }) { return p }
    return paths.sorted { a, b in
        let fa = a.contains("/"), fb = b.contains("/")
        if fa != fb { return fa }
        return a.count != b.count ? a.count < b.count : a < b
    }[0]
}

// MARK: - Duplicate cleanup (verify, move, undo)

struct CleanupPlan {
    let id: String
    let paths: [String]
    let keeper: String
}

struct CleanupResult: Equatable {
    var moved = 0
    var differentContents = 0      // looked alike (name + size) but bytes differ: left alone
    var protectedSkipped = 0       // in a protected folder: left alone
    var errors = 0
    var identicalSets = Set<String>()
    var differingSets = Set<String>()
}

struct DuplicateCleaner {
    let root: URL
    var fm = FileManager.default

    var stateDir: URL { root.appendingPathComponent(".iphone-import", isDirectory: true) }
    var logURL: URL { stateDir.appendingPathComponent("moves.tsv") }
    var reviewFolder: URL { root.appendingPathComponent(duplicatesFolderName, isDirectory: true) }

    func run(_ plans: [CleanupPlan], toTrash: Bool, protected: Set<String> = [],
             progress: ((Int, CleanupResult) -> Void)? = nil) -> CleanupResult {
        let batch = ISO8601DateFormatter().string(from: Date()) + "-" + UUID().uuidString.prefix(6)
        var r = CleanupResult()
        for (i, plan) in plans.enumerated() {
            defer { progress?(i + 1, r) }
            guard let keepHash = sha256(root.appendingPathComponent(plan.keeper)) else { r.errors += 1; continue }
            var allSame = true
            for p in plan.paths where p != plan.keeper {
                if protected.contains(topFolder(p)) { r.protectedSkipped += 1; continue }
                let src = root.appendingPathComponent(p)
                guard sha256(src) == keepHash else { allSame = false; r.differentContents += 1; continue }
                do {
                    let dest: URL
                    if toTrash {
                        var out: NSURL?
                        try fm.trashItem(at: src, resultingItemURL: &out)
                        guard let o = out as URL? else { throw CocoaError(.fileWriteUnknown) }
                        dest = o
                    } else {
                        let want = reviewFolder.appendingPathComponent(p)
                        try fm.createDirectory(at: want.deletingLastPathComponent(), withIntermediateDirectories: true)
                        dest = ImportPaths.uniqueTarget(in: want.deletingLastPathComponent(), name: want.lastPathComponent, fm: fm)
                        try fm.moveItem(at: src, to: dest)
                    }
                    // Logged right after each move, so a crash or power cut mid-cleanup can still be undone.
                    appendText("\(batch)\t\(p)\t\(dest.path)\n", to: logURL)
                    r.moved += 1
                } catch { r.errors += 1 }
            }
            if allSame { r.identicalSets.insert(plan.id) } else { r.differingSets.insert(plan.id) }
        }
        return r
    }

    var canUndo: Bool { ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").contains("\t") }

    /// Puts back every file moved by the most recent cleanup. Returns how many were restored.
    @discardableResult
    func undoLast() -> Int {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return 0 }
        let lines = text.split(separator: "\n").map(String.init)
        guard let last = lines.last?.split(separator: "\t").first.map(String.init) else { return 0 }
        var restored = 0
        var keep = [String]()
        for l in lines {
            let parts = l.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, parts[0] == last else { keep.append(l); continue }
            let back = root.appendingPathComponent(parts[1])
            if fm.fileExists(atPath: parts[2]), !fm.fileExists(atPath: back.path) {
                try? fm.createDirectory(at: back.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? fm.moveItem(atPath: parts[2], toPath: back.path)) != nil {
                    restored += 1
                    removeEmptyParents(of: URL(fileURLWithPath: parts[2]), upTo: reviewFolder)
                }
            }
        }
        try? (keep.isEmpty ? "" : keep.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        return restored
    }

    /// Removes now-empty folders (and macOS "._" helper files) from `url`'s parent up to and including `top`.
    private func removeEmptyParents(of url: URL, upTo top: URL) {
        var dir = url.deletingLastPathComponent()
        let topPath = top.standardizedFileURL.path
        while dir.standardizedFileURL.path.hasPrefix(topPath) {
            let kids = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? ["?"]
            let real = kids.filter { !$0.hasPrefix("._") && $0 != ".DS_Store" }
            guard real.isEmpty else { return }
            for k in kids { try? fm.removeItem(at: dir.appendingPathComponent(k)) }
            try? fm.removeItem(at: dir)
            if dir.standardizedFileURL.path == topPath { return }
            dir = dir.deletingLastPathComponent()
        }
    }
}

func sha256(_ url: URL) -> SHA256.Digest? {
    guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? h.close() }
    var hasher = SHA256()
    while let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return hasher.finalize()
}

func appendText(_ s: String, to url: URL) {
    let fm = FileManager.default
    try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
    if let h = try? FileHandle(forWritingTo: url) {
        _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(s.utf8)); try? h.close()
    }
}

// MARK: - Optional JPEG conversion

enum PhotoFormat: String, CaseIterable, Identifiable {
    case original, jpeg
    var id: String { rawValue }
    var label: String {
        switch self {
        case .original: return "Original (exact copy, best quality)"
        case .jpeg: return "Convert HEIC to JPEG (most compatible)"
        }
    }
}

enum PhotoConverter {
    static let convertible: Set<String> = ["HEIC", "HEIF"]

    /// Re-encodes an image as JPEG at the given quality (1.0 = maximum), keeping all metadata
    /// (date taken, location, camera, orientation) and full resolution.
    static func toJPEG(_ src: URL, _ dst: URL, quality: Double = 1.0) throws {
        guard let source = CGImageSourceCreateWithURL(src as CFURL, nil),
              let out = CGImageDestinationCreateWithURL(dst as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImageFromSource(out, source, 0, opts as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Converts into a temporary file next to `dst` first, then renames it into place, so an interrupted
    /// conversion never leaves a half-written photo at the final path.
    static func toJPEGSafely(_ src: URL, _ dst: URL, staging: URL, quality: Double = 1.0) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let part = staging.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? fm.removeItem(at: part) }
        try toJPEG(src, part, quality: quality)
        try fm.moveItem(at: part, to: dst)
    }
}

// MARK: - Recovery after a crash, quit or unplug

enum Recovery {
    /// Removes partial downloads left in `<destination>/.iphone-import/tmp` by an import that was
    /// interrupted (app quit, crash, power cut, drive or phone unplugged). Finished imports are never
    /// in tmp: a file is moved out of it only after its size is verified.
    @discardableResult
    static func clearStaleDownloads(root: URL, fm: FileManager = .default) -> Int {
        let tmp = root.appendingPathComponent(".iphone-import/tmp", isDirectory: true)
        let n = (try? fm.contentsOfDirectory(atPath: tmp.path).count) ?? 0
        try? fm.removeItem(at: tmp)
        return n
    }
}
