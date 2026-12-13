import Foundation
import ImageIO
import AVFoundation
import Vision
import CoreLocation
import UniformTypeIdentifiers

// Organize: sorts photos and videos already on the destination into one layout,
//   <Target>/<Year>/<Year-Month - Place, Place>/<Photos | Group photos | Videos | Screenshots>/
// where <Target> is one folder, the top of the drive, or each chosen folder itself (in place).
// Pure planning lives in OrganizePlanner so it can be unit-tested. Safety rules:
//   • Never overwrites: a clash gets a numbered name (IMG_0001_1.HEIC).
//   • Only photos and videos move. Movies (MKV, AVI, WEBM) and every other file stay where they are.
//   • Protected folders are never touched.
//   • Every move is logged in .iphone-import/organize.tsv and the last run can be undone.
//   • Face detection runs on this Mac. Place names are the only thing that goes online (optional):
//     one rough position (about 10 km) per area, sent to Apple's geocoder, cached on the drive.

// MARK: - What a file is

enum MediaKind: String, Codable { case photo, video, screenshot, sidecar }

struct MediaInfo: Codable, Equatable {
    var rel: String
    var kind: MediaKind
    var date: Date?
    var lat: Double?
    var lon: Double?
    var faces: Int = 0
}

/// Files that belong to another file (Photos edits, DJI previews) and travel with it.
let sidecarExts: Set<String> = ["AAE", "LRF", "THM", "XMP", "DAT"]
/// Media the organizer never moves: films and downloads, not camera files.
let organizeSkipExts: Set<String> = ["MKV", "AVI", "WEBM"]

func isOrganizable(_ name: String) -> Bool {
    let ext = (name as NSString).pathExtension.uppercased()
    if name.hasPrefix(".") || organizeSkipExts.contains(ext) { return false }
    return mediaExts.contains(ext) || sidecarExts.contains(ext)
}

enum OrganizeCategory: String, CaseIterable, Codable {
    case photos = "Photos", groups = "Group photos", videos = "Videos", screenshots = "Screenshots"
    var icon: String {
        switch self {
        case .photos: return "photo"
        case .groups: return "person.3"
        case .videos: return "video"
        case .screenshots: return "camera.viewfinder"
        }
    }
}

/// Where organized files end up.
enum OrganizeDestination: String, CaseIterable, Codable, Identifiable {
    case oneFolder      // <targetFolder>/2026/…
    case driveTop       // 2026/… directly at the top of the drive
    case inPlace        // each chosen folder gets its own 2026/… inside it
    var id: String { rawValue }
}

struct OrganizeOptions: Equatable {
    var destination: OrganizeDestination = .oneFolder
    /// For `.oneFolder`: a path relative to the drive, may be nested ("Media/Photos & Videos").
    var targetFolder = "Photos & Videos"
    var layout: FolderLayout = .yearMonth
    var splitByType = true
    var groupMinFaces = 3
    var placeNames = true
    var skipHomePlace = true
}

struct OrganizeMove: Equatable { let from: String; let to: String }

// MARK: - Planning (pure)

enum OrganizePlanner {
    static let unknownDate = "Unknown Date"

    /// ~10 km grid cell used to look up and cache place names.
    static func cellKey(_ lat: Double, _ lon: Double) -> String {
        String(format: "%.1f,%.1f", (lat * 10).rounded() / 10, (lon * 10).rounded() / 10)
    }

    static func category(_ m: MediaInfo, minFaces: Int) -> OrganizeCategory {
        switch m.kind {
        case .video: return .videos
        case .screenshot: return .screenshots
        case .photo, .sidecar: return m.faces >= minFaces ? .groups : .photos
        }
    }

    /// The date part of the folder path for a layout, e.g. "2026/2026-05". Nil = no date folders.
    static func datePath(_ date: Date?, layout: FolderLayout) -> String? {
        guard layout != .flat else { return nil }
        guard let date, date != .distantPast else { return unknownDate }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = layout.rawValue
        return f.string(from: date)
    }

    /// Home: the place that shows up across many months (not just the most photos, which a big trip can win).
    /// Needs at least 3 months with a location, and to appear in 40% of them. Left out of folder names.
    static func homePlace(_ infos: [MediaInfo], places: [String: String]) -> String? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM"
        var monthsWith = [String: Set<String>](), months = Set<String>()
        for m in infos {
            guard let p = place(m, places), let d = m.date else { continue }
            let mo = f.string(from: d)
            months.insert(mo); monthsWith[p, default: []].insert(mo)
        }
        guard months.count >= 3, let top = monthsWith.max(by: { $0.value.count < $1.value.count }),
              top.value.count >= 3, Double(top.value.count) >= 0.4 * Double(months.count) else { return nil }
        return top.key
    }

    static func place(_ m: MediaInfo, _ places: [String: String]) -> String? {
        guard let la = m.lat, let lo = m.lon else { return nil }
        return places[cellKey(la, lo)].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Up to two places that make up a real share of a folder's photos (at least 5 items and 15%).
    static func label(for items: [MediaInfo], places: [String: String], home: String?) -> String? {
        var c = [String: Int]()
        var geotagged = 0
        for m in items {
            guard let p = place(m, places) else { continue }
            geotagged += 1
            if p != home { c[p, default: 0] += 1 }
        }
        let top = c.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(2).filter { $0.value >= 5 && Double($0.value) >= 0.15 * Double(geotagged) }
        return top.isEmpty ? nil : top.map(\.key).joined(separator: ", ")
    }

    /// Same file, different spelling of the name: IMG_E1234 (edited) and IMG_O1234 belong with IMG_1234.
    static func pairStem(_ name: String) -> String {
        var s = (name as NSString).deletingPathExtension.uppercased()
        if let r = s.range(of: #"^IMG_[EO](?=\d)"#, options: .regularExpression) { s.replaceSubrange(r, with: "IMG_") }
        if let r = s.range(of: #"( \d+|_\d)$"#, options: .regularExpression) { s.removeSubrange(r) }
        return s
    }

    /// A typed folder path, tidied: no leading/trailing slashes or spaces, no "." parts.
    /// Nil if it tries to leave the drive ("..") or is absolute.
    static func cleanPath(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("/") || t.hasPrefix("~") { return nil }
        var parts = [String]()
        for p in t.split(separator: "/") {
            let c = p.trimmingCharacters(in: .whitespaces)
            if c.isEmpty || c == "." { continue }
            if c == ".." { return nil }
            parts.append(c)
        }
        return parts.joined(separator: "/")
    }

    /// Whether `rel` is `folder` or inside it ("" is the whole drive).
    static func isInside(_ rel: String, _ folder: String) -> Bool {
        folder.isEmpty || rel == folder || rel.hasPrefix(folder + "/")
    }

    /// The folder a file's year folders go into ("" = the top of the drive).
    /// - roots: the folders being organized; for `.inPlace` a file goes into the deepest one that holds it
    ///   ("" holds only loose files at the top). A file outside them all stays in its top-level folder.
    static func targetRoot(for rel: String, options o: OrganizeOptions, roots: [String]) -> String {
        switch o.destination {
        case .oneFolder: return cleanPath(o.targetFolder) ?? o.targetFolder
        case .driveTop: return ""
        case .inPlace:
            let holders = roots.filter { $0.isEmpty ? !rel.contains("/") : rel.hasPrefix($0 + "/") }
            return holders.max(by: { $0.count < $1.count }) ?? topFolder(rel)
        }
    }

    /// Every folder that year folders can be made in, for this choice of destination.
    static func targetRoots(options o: OrganizeOptions, roots: [String]) -> [String] {
        switch o.destination {
        case .oneFolder: return [cleanPath(o.targetFolder) ?? o.targetFolder]
        case .driveTop: return [""]
        case .inPlace: return Array(Set(roots)).sorted()
        }
    }

    /// Plans every move.
    /// - roots: the folders being organized ("" = loose files at the top). Only used by `.inPlace`.
    /// - existingFolders: date folders already in each target, keyed by target ("" = top of the drive), then by
    ///   date path ("2026/2026-05"), so new photos join "2026-05 - Grand Teton NP" instead of starting a second one.
    /// - knownHome: home found on an earlier, bigger run; used when these files alone can't tell (one trip).
    /// - exists: whether a relative path is already taken on the drive (case-insensitive file systems).
    static func plan(_ infos: [MediaInfo], places: [String: String], options o: OrganizeOptions,
                     roots: [String] = [], existingFolders: [String: [String: String]] = [:], knownHome: String? = nil,
                     exists: (String) -> Bool = { _ in false }) -> [OrganizeMove] {
        let home = o.placeNames && o.skipHomePlace ? (homePlace(infos, places: places) ?? knownHome) : nil
        let mains = infos.filter { $0.kind != .sidecar }
        var targetOf = [String: String]()
        for m in infos { targetOf[m.rel] = targetRoot(for: m.rel, options: o, roots: roots) }

        // Folder name for each (target, date path): each target names its own months.
        var groups = [String: [MediaInfo]]()
        for m in mains {
            if let d = datePath(m.date, layout: o.layout) { groups["\(targetOf[m.rel] ?? "")\n\(d)", default: []].append(m) }
        }
        var folderFor = [String: String]()
        for (key, items) in groups {
            let t = String(key[..<key.firstIndex(of: "\n")!]), d = String(key[key.index(after: key.firstIndex(of: "\n")!)...])
            if let existing = existingFolders[t]?[d] { folderFor[key] = existing; continue }
            var name = d
            if o.placeNames, d != unknownDate, let l = label(for: items, places: places, home: home) {
                let parts = d.split(separator: "/").map(String.init)
                name = (parts.dropLast() + ["\(parts.last!) - \(sanitize(l))"]).joined(separator: "/")
            }
            folderFor[key] = name
        }

        func dir(_ m: MediaInfo, as cat: OrganizeCategory? = nil) -> String {
            let t = targetOf[m.rel] ?? ""
            var parts = [t]
            if let d = datePath(m.date, layout: o.layout) { parts.append(folderFor["\(t)\n\(d)"] ?? d) }
            if o.splitByType { parts.append((cat ?? category(m, minFaces: o.groupMinFaces)).rawValue) }
            return parts.filter { !$0.isEmpty }.joined(separator: "/")
        }

        var taken = Set<String>()      // planned destinations, lowercased
        var moves = [OrganizeMove]()
        func add(_ from: String, toDir d: String) {
            let name = (from as NSString).lastPathComponent
            var to = d.isEmpty ? name : "\(d)/\(name)"
            if to == from { taken.insert(to.lowercased()); return }
            let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            var n = 1
            while taken.contains(to.lowercased()) || (exists(to) && to.lowercased() != from.lowercased()) {
                let numbered = ext.isEmpty ? "\(base)_\(n)" : "\(base)_\(n).\(ext)"
                to = d.isEmpty ? numbered : "\(d)/\(numbered)"
                n += 1
            }
            taken.insert(to.lowercased())
            if to != from { moves.append(OrganizeMove(from: from, to: to)) }
        }

        // Main files first; remember where each went so its sidecars follow.
        var mainDir = [String: String]()
        for m in mains.sorted(by: { $0.rel < $1.rel }) {
            let d = dir(m)
            add(m.rel, toDir: d)
            mainDir["\((m.rel as NSString).deletingLastPathComponent)|\(pairStem((m.rel as NSString).lastPathComponent))"] = d
        }
        for s in infos.filter({ $0.kind == .sidecar }).sorted(by: { $0.rel < $1.rel }) {
            let key = "\((s.rel as NSString).deletingLastPathComponent)|\(pairStem((s.rel as NSString).lastPathComponent))"
            add(s.rel, toDir: mainDir[key] ?? dir(s, as: .photos))
        }
        return moves
    }

    static func sanitize(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}

// MARK: - What to organize

/// The user's choice of what to organize on a drive.
struct OrganizeScope: Codable, Equatable {
    var entireDrive = false
    /// Chosen folders (paths relative to the drive, any depth). Used when `entireDrive` is off.
    var folders: [String] = []
    /// Photos and videos lying loose at the top of the drive.
    var includeLoose = true
    /// Folders never entered (paths relative to the drive, any depth).
    var excluded: [String] = []
}

enum OrganizeScanner {
    static func isDateFolder(_ name: String) -> Bool {
        name == OrganizePlanner.unknownDate || name.range(of: #"^\d{4}(-\d{2})?"#, options: .regularExpression) != nil
    }

    /// System, app and developer folders that never hold camera files.
    static func isSkippedFolder(_ name: String) -> Bool {
        name.hasPrefix(".") || skipDirNames.contains(name) || skipDirExts.contains((name as NSString).pathExtension.lowercased())
    }

    /// Visible, non-system folders at the top of the drive, sorted like Finder.
    static func topLevelFolders(root: URL) -> [String] {
        let kids = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        return kids.filter { u in
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return v?.isDirectory == true && v?.isSymbolicLink != true && !isSkippedFolder(u.lastPathComponent)
        }.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Chosen folders with nested ones dropped (organizing "Trips" already covers "Trips/Japan").
    static func outermost(_ folders: [String]) -> [String] {
        let clean = Set(folders.compactMap(OrganizePlanner.cleanPath).filter { !$0.isEmpty })
        return clean.filter { f in !clean.contains { $0 != f && OrganizePlanner.isInside(f, $0) } }.sorted()
    }

    /// Whether a folder is off limits: excluded by the user, or under a protected top-level folder.
    static func isBlocked(_ rel: String, excluded: [String], protected: Set<String>) -> Bool {
        if let top = rel.split(separator: "/").first, protected.contains(String(top)) { return true }
        return excluded.contains { !$0.isEmpty && OrganizePlanner.isInside(rel, $0) }
    }

    /// Lists every file to organize (photos and videos, with their sidecars) and counts the other files left alone.
    /// Safety: protected and excluded folders are never entered, nor system, hidden or app folders. Inside a target
    /// folder only its date folders are re-sorted, so your own folders there (Drone, Albums…) stay as they are.
    /// The top of the drive is never treated that way: what's there is organized only if you chose it.
    /// For `.inPlace` the chosen folders are the targets and are organized whole.
    static func candidates(root: URL, scope: OrganizeScope, options: OrganizeOptions,
                           protected: Set<String>, fm: FileManager = .default) -> (files: [String], skipped: Int) {
        var out = [String](), skipped = 0
        let excluded = scope.excluded.compactMap(OrganizePlanner.cleanPath)
        if scope.includeLoose && !protected.contains("") {
            for n in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !n.hasPrefix(".") {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: root.appendingPathComponent(n).path, isDirectory: &isDir), !isDir.boolValue else { continue }
                if isOrganizable(n) { out.append(n) } else { skipped += 1 }
            }
        }
        let starts = (scope.entireDrive ? topLevelFolders(root: root) : outermost(scope.folders))
            .filter { !isBlocked($0, excluded: excluded, protected: protected) }
        let dateOnly: Set<String> = options.destination == .oneFolder
            ? Set(OrganizePlanner.targetRoots(options: options, roots: []).filter { !$0.isEmpty }) : []
        var stack = starts
        while let rel = stack.popLast() {
            let url = root.appendingPathComponent(rel, isDirectory: true)
            guard let kids = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                         options: [.skipsHiddenFiles]) else { continue }
            for k in kids {
                let v = try? k.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if v?.isSymbolicLink == true { continue }
                let name = k.lastPathComponent, childRel = "\(rel)/\(name)"
                if v?.isDirectory == true {
                    if isSkippedFolder(name) || isBlocked(childRel, excluded: excluded, protected: protected) { continue }
                    if dateOnly.contains(rel) && !isDateFolder(name) { continue }
                    stack.append(childRel)
                } else if isOrganizable(name) { out.append(childRel) } else { skipped += 1 }
            }
        }
        return (out.sorted(), skipped)
    }
}

// MARK: - Reading a file (date, place, faces)

enum MediaInspector {
    /// Memory from each file (image data, face detection, video metadata) is released before the next
    /// one, so organizing tens of thousands of files doesn't build up gigabytes.
    static func inspect(_ url: URL, rel: String, detectFaces: Bool) -> MediaInfo {
        autoreleasepool { inspectFile(url, rel: rel, detectFaces: detectFaces) }
    }

    private static func inspectFile(_ url: URL, rel: String, detectFaces: Bool) -> MediaInfo {
        let ext = url.pathExtension.uppercased()
        let fileDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if sidecarExts.contains(ext) { return MediaInfo(rel: rel, kind: .sidecar, date: fileDate) }
        if videoExts.contains(ext) { return video(url, rel: rel, fallback: fileDate) }
        return image(url, rel: rel, fallback: fileDate, detectFaces: detectFaces)
    }

    private static let exifDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    static func image(_ url: URL, rel: String, fallback: Date?, detectFaces: Bool) -> MediaInfo {
        var info = MediaInfo(rel: rel, kind: .photo, date: fallback)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return info }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        if let s = exif?[kCGImagePropertyExifDateTimeOriginal] as? String ?? tiff?[kCGImagePropertyTIFFDateTime] as? String,
           let d = exifDate.date(from: s) { info.date = d }
        if let g = p[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           var la = g[kCGImagePropertyGPSLatitude] as? Double, var lo = g[kCGImagePropertyGPSLongitude] as? Double {
            if (g[kCGImagePropertyGPSLatitudeRef] as? String) == "S" { la = -la }
            if (g[kCGImagePropertyGPSLongitudeRef] as? String) == "W" { lo = -lo }
            if la != 0 || lo != 0 { info.lat = la; info.lon = lo }
        }
        let comment = (exif?[kCGImagePropertyExifUserComment] as? String ?? "").lowercased()
        let isPNG = (CGImageSourceGetType(src) as String?) == UTType.png.identifier
        if comment.contains("screenshot") || (isPNG && tiff?[kCGImagePropertyTIFFMake] == nil) {
            info.kind = .screenshot
            return info
        }
        info.faces = detectFaces ? faces(src) : -1    // -1: not checked yet
        return info
    }

    /// Faces big enough to be people in the photo (tiny background faces are ignored).
    static func faces(_ src: CGImageSource) -> Int {
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 1024,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return 0 }
        let req = VNDetectFaceRectanglesRequest()
        guard (try? VNImageRequestHandler(cgImage: img).perform([req])) != nil else { return 0 }
        return (req.results ?? []).filter { $0.boundingBox.width * $0.boundingBox.height >= 0.002 }.count
    }

    static func video(_ url: URL, rel: String, fallback: Date?) -> MediaInfo {
        var info = MediaInfo(rel: rel, kind: .video, date: fallback)
        let asset = AVURLAsset(url: url)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            if let cd = try? await asset.load(.creationDate), let d = try? await cd.load(.dateValue) { info.date = d }
            var items = (try? await asset.load(.metadata)) ?? []
            items += (try? await asset.load(.commonMetadata)) ?? []
            for it in items {
                let id = it.identifier?.rawValue.lowercased() ?? ""
                guard id.contains("iso6709") || id.contains("location") || id.contains("xyz"),
                      let s = try? await it.load(.stringValue), let (la, lo) = parseISO6709(s) else { continue }
                info.lat = la; info.lon = lo
                break
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 20)
        return info
    }

    /// "+34.0522-118.2437+089.000/" → (34.0522, -118.2437)
    static func parseISO6709(_ s: String) -> (Double, Double)? {
        guard let r = try? NSRegularExpression(pattern: #"^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)"#),
              let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let a = Range(m.range(at: 1), in: s), let b = Range(m.range(at: 2), in: s),
              let la = Double(s[a]), let lo = Double(s[b]), la != 0 || lo != 0 else { return nil }
        return (la, lo)
    }
}

/// Remembers what was read about each file (by name, size and date), so a second run is instant.
final class MediaInfoCache {
    private let url: URL
    private var map: [String: MediaInfo]
    private let lock = NSLock()

    init(root: URL) {
        url = root.appendingPathComponent(".iphone-import/media-info.json")
        map = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: MediaInfo].self, from: $0) } ?? [:]
    }

    static func key(_ url: URL) -> String? {
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let s = v.fileSize, let m = v.contentModificationDate else { return nil }
        return "\(url.lastPathComponent.uppercased())|\(s)|\(Int(m.timeIntervalSince1970))"
    }

    func get(_ key: String, faces: Bool) -> MediaInfo? {
        lock.lock(); defer { lock.unlock() }
        guard let m = map[key] else { return nil }
        return faces && m.kind == .photo && m.faces < 0 ? nil : m
    }
    func set(_ key: String, _ m: MediaInfo) { lock.lock(); map[key] = m; lock.unlock() }
    func save() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(map) { try? d.write(to: url, options: .atomic) }
    }
}

// MARK: - Place names

final class PlaceNamer {
    private let url: URL
    private(set) var names: [String: String]

    init(root: URL) {
        url = root.appendingPathComponent(".iphone-import/places.json")
        names = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// A real photo position in each cell, so a lookup names where photos were taken,
    /// not the cell's rounded corner (Paris photos were coming back as "Clichy").
    private var samples: [String: (Double, Double)] = [:]

    func missing(_ infos: [MediaInfo]) -> [String] {
        for m in infos { if let la = m.lat, let lo = m.lon { let k = OrganizePlanner.cellKey(la, lo); if samples[k] == nil { samples[k] = (la, lo) } } }
        return samples.keys.filter { names[$0] == nil }.sorted()
    }

    /// Looks up each missing cell with Apple's geocoder, slowly enough to stay under its rate limit.
    func lookUp(_ cells: [String], progress: @escaping (Int) -> Void, cancelled: () -> Bool) async {
        let geocoder = CLGeocoder()
        for (i, c) in cells.enumerated() {
            if cancelled() { break }
            let p = samples[c].map { [$0.0, $0.1] } ?? c.split(separator: ",").compactMap { Double($0) }
            guard p.count == 2 else { continue }
            for attempt in 0..<3 {
                if let marks = try? await geocoder.reverseGeocodeLocation(CLLocation(latitude: p[0], longitude: p[1])) {
                    names[c] = marks.first.map(Self.name) ?? ""
                    break
                }
                try? await Task.sleep(nanoseconds: UInt64(4 + attempt * 4) * 1_000_000_000)
            }
            progress(i + 1)
            if i % 10 == 9 { save() }
            try? await Task.sleep(nanoseconds: 1_250_000_000)
        }
        save()
    }

    static func name(_ m: CLPlacemark) -> String {
        if let area = m.areasOfInterest?.first, area.count <= 32,
           area.range(of: "National|State Park|Forest|Monument", options: .regularExpression) != nil {
            return area.replacingOccurrences(of: "National Park", with: "NP").replacingOccurrences(of: "National Forest", with: "NF")
        }
        let us = m.isoCountryCode == "US"
        if let city = m.locality ?? m.subAdministrativeArea {
            return us ? "\(city), \(stateCode(m.administrativeArea) ?? "")".trimmingCharacters(in: CharacterSet(charactersIn: ", "))
                      : "\(city), \(m.country ?? "")".trimmingCharacters(in: CharacterSet(charactersIn: ", "))
        }
        return (us ? m.administrativeArea : m.country) ?? ""
    }

    static func stateCode(_ s: String?) -> String? {
        guard let s else { return nil }
        let codes = ["Alabama": "AL", "Alaska": "AK", "Arizona": "AZ", "Arkansas": "AR", "California": "CA", "Colorado": "CO",
                     "Connecticut": "CT", "Delaware": "DE", "Florida": "FL", "Georgia": "GA", "Hawaii": "HI", "Idaho": "ID",
                     "Illinois": "IL", "Indiana": "IN", "Iowa": "IA", "Kansas": "KS", "Kentucky": "KY", "Louisiana": "LA",
                     "Maine": "ME", "Maryland": "MD", "Massachusetts": "MA", "Michigan": "MI", "Minnesota": "MN",
                     "Mississippi": "MS", "Missouri": "MO", "Montana": "MT", "Nebraska": "NE", "Nevada": "NV",
                     "New Hampshire": "NH", "New Jersey": "NJ", "New Mexico": "NM", "New York": "NY", "North Carolina": "NC",
                     "North Dakota": "ND", "Ohio": "OH", "Oklahoma": "OK", "Oregon": "OR", "Pennsylvania": "PA",
                     "Rhode Island": "RI", "South Carolina": "SC", "South Dakota": "SD", "Tennessee": "TN", "Texas": "TX",
                     "Utah": "UT", "Vermont": "VT", "Virginia": "VA", "Washington": "WA", "West Virginia": "WV",
                     "Wisconsin": "WI", "Wyoming": "WY", "District of Columbia": "DC"]
        return codes[s] ?? s
    }

    func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(names) { try? d.write(to: url, options: .atomic) }
    }
}

// MARK: - Moving (logged, undoable)

struct OrganizeResult: Equatable { var moved = 0, errors = 0 }

struct Organizer {
    let root: URL
    var fm = FileManager.default
    /// Folders that are never removed even when emptied (the folders you chose and the targets).
    var keep: Set<String> = []
    var logURL: URL { root.appendingPathComponent(".iphone-import/organize.tsv") }

    func run(_ moves: [OrganizeMove], progress: ((Int, OrganizeResult) -> Void)? = nil,
             cancelled: () -> Bool = { false }) -> OrganizeResult {
        let batch = ISO8601DateFormatter().string(from: Date()) + "-" + UUID().uuidString.prefix(6)
        var r = OrganizeResult()
        var emptied = Set<String>()
        for (i, m) in moves.enumerated() {
            if cancelled() { break }
            defer { progress?(i + 1, r) }
            let src = root.appendingPathComponent(m.from)
            var dst = root.appendingPathComponent(m.to)
            do {
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dst.path) {   // appeared since planning: never overwrite
                    dst = ImportPaths.uniqueTarget(in: dst.deletingLastPathComponent(), name: dst.lastPathComponent, fm: fm)
                }
                try fm.moveItem(at: src, to: dst)
                moveAppleDouble(from: src, to: dst)
                appendText("\(batch)\t\(m.from)\t\(rel(dst))\n", to: logURL)
                emptied.insert((m.from as NSString).deletingLastPathComponent)
                r.moved += 1
            } catch { r.errors += 1 }
        }
        for d in emptied { removeEmptyFolders(from: d) }
        return r
    }

    var canUndo: Bool { ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").contains("\t") }

    /// Puts back every file moved by the most recent run. Returns how many were restored.
    @discardableResult
    func undoLast() -> Int {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return 0 }
        let lines = text.split(separator: "\n").map(String.init)
        guard let last = lines.last?.split(separator: "\t").first.map(String.init) else { return 0 }
        var restored = 0, keep = [String](), emptied = Set<String>()
        for l in lines {
            let p = l.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard p.count == 3, p[0] == last else { keep.append(l); continue }
            let now = root.appendingPathComponent(p[2]), back = root.appendingPathComponent(p[1])
            guard fm.fileExists(atPath: now.path), !fm.fileExists(atPath: back.path) else { continue }
            try? fm.createDirectory(at: back.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.moveItem(at: now, to: back)) != nil {
                moveAppleDouble(from: now, to: back)
                emptied.insert((p[2] as NSString).deletingLastPathComponent)
                restored += 1
            }
        }
        for d in emptied { removeEmptyFolders(from: d) }
        try? (keep.isEmpty ? "" : keep.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        return restored
    }

    private func rel(_ u: URL) -> String {
        String(u.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
    }

    /// exFAT and FAT drives keep Finder info in a "._name" file next to each file; it moves along.
    private func moveAppleDouble(from: URL, to: URL) {
        let a = from.deletingLastPathComponent().appendingPathComponent("._" + from.lastPathComponent)
        let b = to.deletingLastPathComponent().appendingPathComponent("._" + to.lastPathComponent)
        if fm.fileExists(atPath: a.path), !fm.fileExists(atPath: b.path) { try? fm.moveItem(at: a, to: b) }
    }

    /// Removes folders left empty (ignoring ._ and .DS_Store helpers), walking up but never past the top level
    /// and never removing a folder in `keep`.
    func removeEmptyFolders(from relDir: String) {
        var d = relDir
        while !d.isEmpty && d != "." && !keep.contains(d) {
            let url = root.appendingPathComponent(d, isDirectory: true)
            guard let kids = try? fm.contentsOfDirectory(atPath: url.path),
                  kids.allSatisfy({ $0.hasPrefix("._") || $0 == ".DS_Store" }) else { return }
            for k in kids { try? fm.removeItem(at: url.appendingPathComponent(k)) }
            guard (try? fm.removeItem(at: url)) != nil else { return }
            let parent = url.deletingLastPathComponent()
            try? fm.removeItem(at: parent.appendingPathComponent("._" + url.lastPathComponent))
            d = (d as NSString).deletingLastPathComponent
        }
    }
}
