import Foundation
import ImageCaptureCore
import AppKit
import Combine
import UniformTypeIdentifiers
import UserNotifications

struct PhoneItem: Identifiable {
    let id: Int
    let file: PhoneAsset
    let name: String
    let size: Int64
    let date: Date
    let key: String
    let isVideo: Bool
    var ext: String { (name as NSString).pathExtension }
}

enum ItemStatus: Equatable {
    case new
    case onDrive([String])          // relative paths where it currently lives
    case importedEarlier(String)    // in the ledger but no longer found on the drive
    case queued, importing, failed(String)

    var isImported: Bool {
        switch self { case .onDrive, .importedEarlier: return true; default: return false }
    }
    var label: String {
        switch self {
        case .new: return "Not imported"
        case .onDrive: return "On drive"
        case .importedEarlier: return "Imported before"
        case .queued: return "Waiting"
        case .importing: return "Importing…"
        case .failed: return "Failed"
        }
    }
}

enum Filter: String, CaseIterable, Identifiable {
    case all = "All", new = "Not imported", imported = "Imported"
    var id: String { rawValue }
    var icon: String {
        switch self { case .all: return "photo.on.rectangle"; case .new: return "circle.dashed"; case .imported: return "checkmark.circle" }
    }
}

enum Mode: Hashable { case phone, duplicates, organize }
enum ViewStyle: String { case grid, list }

enum FolderLayout: String, CaseIterable, Identifiable {
    /// The saved choice, or Year / Month for new users. (Careful: `flat`'s raw value is "", so a missing
    /// setting must not fall back to "".)
    static func saved(_ raw: String?) -> FolderLayout { raw.flatMap(FolderLayout.init(rawValue:)) ?? .yearMonth }
    case yearMonth = "yyyy/yyyy-MM", month = "yyyy-MM", yearDay = "yyyy/yyyy-MM-dd", flat = ""
    var id: String { rawValue }
    var label: String {
        switch self {
        case .yearMonth: return "Year / Month  (2026/2026-12)"
        case .month: return "Month  (2026-12)"
        case .yearDay: return "Year / Day  (2026/2026-12-12)"
        case .flat: return "No subfolders"
        }
    }
}

struct MonthSection: Identifiable {
    let id: String
    let title: String
    let items: [PhoneItem]
    let newCount: Int
}

struct Counts { var total = 0, imported = 0, new = 0; var newBytes: Int64 = 0 }

/// A top-level folder on the destination, with how many of the phone's items have a copy in it.
struct DriveFolder: Identifiable, Hashable {
    let name: String        // "" = top level of the drive
    let phoneItems: Int
    var id: String { name }
    var title: String { name.isEmpty ? "Top level" : name }
}

struct Destination: Identifiable, Hashable {
    enum Kind { case external, network, folder }
    let url: URL
    let kind: Kind
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var icon: String {
        switch kind { case .external: return "externaldrive.fill"; case .network: return "externaldrive.connected.to.line.below.fill"; case .folder: return "folder.fill" }
    }
}

enum IndexState: Equatable {
    case noDrive, scanning(folders: Int, files: Int), ready(files: Int)
}

struct ImportJob {
    var total: Int
    var done = 0, failed = 0, skipped = 0
    var bytesTotal: Int64
    var bytesDone: Int64 = 0
    var currentName = ""
    var currentFraction = 0.0
    var currentSize: Int64 = 0
    var started = Date()
    var finished = false
    var paused = false
    var interruption: String?      // why the import stopped early (phone or drive unplugged)

    var fraction: Double {
        bytesTotal > 0 ? min(1, (Double(bytesDone) + currentFraction * Double(currentSize)) / Double(bytesTotal)) : 0
    }
    var rate: Double { Double(bytesDone) / max(Date().timeIntervalSince(started), 1) }
    var etaText: String {
        guard rate > 0, !finished else { return "" }
        let secs = Double(bytesTotal - bytesDone) / rate
        let f = DateComponentsFormatter()
        f.allowedUnits = secs > 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .short
        return "about \(f.string(from: secs) ?? "") left"
    }
}

final class AppModel: ObservableObject {
    let phone = PhoneService()
    lazy var dupes = DuplicatesModel(app: self)
    lazy var organize = OrganizeModel(app: self)
    private var jobImported: [String] = []     // paths imported by the current job, for Organize

    // Settings
    @Published var drivePath: String { didSet { UserDefaults.standard.set(drivePath, forKey: "drivePath"); loadDrive() } }
    @Published var destFolder: String { didSet { UserDefaults.standard.set(destFolder, forKey: "destFolder") } }
    @Published var layout: FolderLayout { didSet { UserDefaults.standard.set(layout.rawValue, forKey: "layout") } }
    @Published var notifyWhenDone: Bool { didSet { UserDefaults.standard.set(notifyWhenDone, forKey: "notifyWhenDone") } }
    @Published var savedFolders: [String] { didSet { UserDefaults.standard.set(savedFolders, forKey: "savedFolders") } }
    @Published var viewStyle: ViewStyle { didSet { UserDefaults.standard.set(viewStyle.rawValue, forKey: "viewStyle") } }
    @Published var photoFormat: PhotoFormat { didSet { UserDefaults.standard.set(photoFormat.rawValue, forKey: "photoFormat") } }
    @Published var alert: String?

    // Browsing
    @Published var mode: Mode = .phone
    @Published var filter: Filter = .all { didSet { rebuild() } }
    @Published var folderFilter: String? { didSet { rebuild() } }
    @Published var search = "" { didSet { rebuild() } }
    @Published var selection = Set<Int>() { didSet { if selection.count == 1 { focused = selection.first } } }
    @Published var focused: Int?
    @Published var tileSize: Double = 130

    // Preview
    @Published var previewURL: URL?
    @Published var previewLoading: String?

    @Published private(set) var sections: [MonthSection] = []
    @Published private(set) var flat: [PhoneItem] = []
    @Published private(set) var counts = Counts()
    @Published private(set) var folders: [DriveFolder] = []
    @Published private(set) var indexState: IndexState = .noDrive
    @Published private(set) var job: ImportJob?
    @Published private(set) var volumes: [URL] = []
    @Published private(set) var freeSpace: Int64 = 0
    @Published private(set) var live: [Int: ItemStatus] = [:]

    private(set) var items: [PhoneItem] = []
    private var byId: [Int: PhoneItem] = [:]
    private(set) var onDrive: [String: [String]] = [:] { didSet { stemIndex = nil } }
    private var stemIndex: [String: [String]]?        // name stem -> paths, for converted-copy matching
    private var modifiedCache: [String: Date] = [:]
    private var ledgerMap: [String: String] = [:]
    private var knownPaths = Set<String>()
    private var sessionAdds: [String: String] = [:]
    private var scanGeneration = 0
    private var queue: [(PhoneItem, String?)] = []
    private var stopRequested = false
    private var progressObs: NSKeyValueObservation?
    private var current: (item: PhoneItem, token: UUID)?
    private var sleepActivity: NSObjectProtocol?
    static weak var shared: AppModel?
    private var memoryGuard: MemoryGuard?
    private var bag = Set<AnyCancellable>()

    var driveURL: URL? { drivePath.isEmpty ? nil : URL(fileURLWithPath: drivePath) }
    var isImporting: Bool { job.map { !$0.finished } ?? false }
    var driveName: String { driveURL?.lastPathComponent ?? "the drive" }

    var destinations: [Destination] {
        var out = volumes.map { v -> Destination in
            let local = (try? v.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
            return Destination(url: v, kind: local ? .external : .network)
        }
        for p in savedFolders where FileManager.default.fileExists(atPath: p) && !out.contains(where: { $0.url.path == p }) {
            out.append(Destination(url: URL(fileURLWithPath: p), kind: .folder))
        }
        if let d = driveURL, !out.contains(where: { $0.url.path == d.path }), FileManager.default.fileExists(atPath: d.path) {
            out.append(Destination(url: d, kind: .folder))
        }
        return out
    }

    init() {
        let ud = UserDefaults.standard
        drivePath = ud.string(forKey: "drivePath") ?? ""
        destFolder = ud.string(forKey: "destFolder") ?? "iPhone Imports"
        layout = FolderLayout.saved(ud.string(forKey: "layout"))
        notifyWhenDone = ud.object(forKey: "notifyWhenDone") as? Bool ?? true
        savedFolders = ud.stringArray(forKey: "savedFolders") ?? []
        viewStyle = ViewStyle(rawValue: ud.string(forKey: "viewStyle") ?? "") ?? .grid
        photoFormat = PhotoFormat(rawValue: ud.string(forKey: "photoFormat") ?? "") ?? .original
        phone.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
        phone.$files.receive(on: RunLoop.main).sink { [weak self] in self?.setFiles($0) }.store(in: &bag)
        AppModel.shared = self
        DispatchQueue.global(qos: .utility).async { PreviewCache.trim() }
        memoryGuard = MemoryGuard { [weak self] event in self?.handleMemory(event) }
        // iPhone unplugged or locked mid-import: stop cleanly instead of failing item after item.
        phone.$state.receive(on: RunLoop.main).sink { [weak self] st in
            guard let self, self.isImporting else { return }
            switch st {
            case .searching: self.abort("Your iPhone was disconnected. Everything copied so far is safe. Reconnect it and click Import to continue.")
            case .locked: self.abort("Your iPhone was locked. Everything copied so far is safe. Unlock it and click Import to continue.")
            default: break
            }
        }.store(in: &bag)
        refreshVolumes()
        if drivePath.isEmpty || !FileManager.default.isWritableFile(atPath: drivePath),
           let v = volumes.first { drivePath = v.path } else { loadDrive() }
        // Testing switch: SHOEBOX_NO_PHONE=1 leaves the iPhone alone (e.g. while Image Capture uses it).
        if let demo = Demo.folder {
            savedFolders = [demo.appendingPathComponent("Demo Drive").path]
            drivePath = savedFolders[0]
            phone.startDemo(demo.appendingPathComponent("Demo iPhone"))
            if Demo.tour { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { DemoTour(model: self).run() } }
        } else if ProcessInfo.processInfo.environment["SHOEBOX_NO_PHONE"] == nil { phone.start() }
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            nc.publisher(for: n).sink { [weak self] _ in
                guard let self else { return }
                self.refreshVolumes()
                if self.isImporting && !FileManager.default.fileExists(atPath: self.drivePath) {
                    self.abort("\(self.driveName) was disconnected. Files already copied are safe. Reconnect it and click Import to continue.")
                }
                if !FileManager.default.fileExists(atPath: self.drivePath) || self.indexState == .noDrive { self.loadDrive() }
            }.store(in: &bag)
        }
    }

    // MARK: Destinations

    func refreshVolumes() {
        if Demo.isOn { volumes = []; return }   // demo shows only the demo drive, never your real disks
        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsRootFileSystemKey, .volumeIsReadOnlyKey]
        volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [])
            .filter { u in
                let v = try? u.resourceValues(forKeys: Set(keys))
                return v?.volumeIsRootFileSystem != true && v?.volumeIsInternal != true && v?.volumeIsReadOnly != true
            }
    }

    func addLocation() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "Choose where your iPhone photos should be imported: a folder on your Mac, a network drive, or an external disk."
        p.prompt = "Use This Location"
        if p.runModal() == .OK, let u = p.url {
            if !savedFolders.contains(u.path) && !volumes.contains(u) { savedFolders.append(u.path) }
            drivePath = u.path
        }
    }

    func removeLocation(_ d: Destination) {
        savedFolders.removeAll { $0 == d.url.path }
        if drivePath == d.url.path { drivePath = volumes.first?.path ?? "" }
    }

    func loadDrive() {
        guard let root = driveURL, FileManager.default.fileExists(atPath: root.path) else {
            indexState = .noDrive; onDrive = [:]; ledgerMap = [:]; rebuild(); return
        }
        let cap = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        freeSpace = max(Int64(cap?.volumeAvailableCapacityForImportantUsage ?? 0), Int64(cap?.volumeAvailableCapacity ?? 0))
        ledgerMap = Ledger(root: root).load()
        if !isImporting { Recovery.clearStaleDownloads(root: root) }   // leftovers from a crash or forced quit
        sessionAdds = [:]
        folderFilter = nil
        let indexer = DriveIndexer(root: root)
        onDrive = indexer.mapFromCache(indexer.loadCache())
        rebuild()
        dupes.reset()
        rescan()
    }

    func rescan() {
        guard let root = driveURL else { return }
        scanGeneration += 1
        let gen = scanGeneration
        indexState = .scanning(folders: 0, files: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var last = Date.distantPast
            let map = DriveIndexer(root: root).scan { d, f in
                guard Date().timeIntervalSince(last) > 0.3 else { return }
                last = Date()
                DispatchQueue.main.async { if gen == self.scanGeneration { self.indexState = .scanning(folders: d, files: f) } }
            }
            DispatchQueue.main.async {
                guard gen == self.scanGeneration else { return }
                var merged = map
                // Files imported this session that the scan may have missed; skip any that were moved
                // since (by Organize or in Finder), or they'd show up twice and look like duplicates.
                self.sessionAdds = self.sessionAdds.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.1).path) }
                for (k, p) in self.sessionAdds where !(merged[k]?.contains(p) ?? false) { merged[k, default: []].append(p) }
                self.onDrive = merged
                self.indexState = .ready(files: merged.values.reduce(0) { $0 + $1.count })
                self.rebuild()
                self.dupes.recompute()
            }
        }
    }

    // MARK: Items & status

    private func setFiles(_ files: [PhoneAsset]) {
        items = files.enumerated().map { i, f in
            let name = f.assetName
            let size = f.assetSize
            return PhoneItem(id: i, file: f, name: name, size: size,
                             date: f.assetDate ?? .distantPast,
                             key: itemKey(name, size),
                             isVideo: videoExts.contains((name as NSString).pathExtension.uppercased()))
        }
        byId = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        live = [:]; selection = []; focused = nil
        rebuild()
    }

    func status(_ item: PhoneItem) -> ItemStatus {
        if let s = live[item.id] { return s }
        if let p = onDrive[item.key], !p.isEmpty { return .onDrive(p) }
        // Imported under another name (converted to JPEG, or renamed _1): found through the ledger.
        if let p = ledgerMap[item.key] { return knownPaths.contains(p) ? .onDrive([p]) : .importedEarlier(p) }
        if let p = convertedCopy(of: item) { return .onDrive([p]) }
        return .new
    }

    /// An earlier JPEG / H.264 copy of this shot on the drive (see ConvertedCopy).
    private func convertedCopy(of item: PhoneItem) -> String? {
        guard let root = driveURL, item.date != .distantPast else { return nil }
        if stemIndex == nil {
            var idx = [String: [String]]()
            for paths in onDrive.values { for p in paths { idx[ConvertedCopy.stem((p as NSString).lastPathComponent), default: []].append(p) } }
            stemIndex = idx
        }
        guard let paths = stemIndex?[ConvertedCopy.stem(item.name)] else { return nil }
        let cands = paths.map { p -> (rel: String, modified: Date) in
            if let d = modifiedCache[p] { return (p, d) }
            let d = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(p).path)[.modificationDate] as? Date) ?? .distantPast
            modifiedCache[p] = d
            return (p, d)
        }
        return ConvertedCopy.match(taken: item.date, candidates: cands)
    }

    func item(_ id: Int) -> PhoneItem? { byId[id] }

    static func topFolder(_ rel: String) -> String { Shoebox.topFolder(rel) }

    func rebuild() {
        knownPaths = Set(onDrive.values.joined())
        var c = Counts()
        c.total = items.count
        var folderCounts = [String: Int]()
        for it in items {
            let s = status(it)
            if s.isImported { c.imported += 1 } else { c.new += 1; c.newBytes += it.size }
            if case .onDrive(let paths) = s {
                for f in Set(paths.map(Self.topFolder)) { folderCounts[f, default: 0] += 1 }
            }
        }
        counts = c
        // Every top-level folder on the destination, plus where phone items live.
        var names = Set(folderCounts.keys)
        if let root = driveURL {
            let kids = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            for k in kids where (try? k.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                && !skipDirNames.contains(k.lastPathComponent) { names.insert(k.lastPathComponent) }
        }
        folders = names.map { DriveFolder(name: $0, phoneItems: folderCounts[$0] ?? 0) }
            .sorted { ($0.phoneItems, $1.name.lowercased()) > ($1.phoneItems, $0.name.lowercased()) }
            .filter { !$0.name.isEmpty || $0.phoneItems > 0 }

        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let visible = items.filter { it in
            let s = status(it)
            switch filter {
            case .all: break
            case .new: if s.isImported { return false }
            case .imported: if !s.isImported { return false }
            }
            if let ff = folderFilter {
                guard case .onDrive(let paths) = s, paths.contains(where: { Self.topFolder($0) == ff }) else { return false }
            }
            return q.isEmpty || it.name.lowercased().contains(q)
        }
        let keyFmt = DateFormatter(); keyFmt.dateFormat = "yyyy-MM"
        let titleFmt = DateFormatter(); titleFmt.dateFormat = "MMMM yyyy"
        let groups = Dictionary(grouping: visible) { keyFmt.string(from: $0.date) }
        sections = groups.keys.sorted(by: >).map { k in
            let its = groups[k]!.sorted { $0.date > $1.date }
            return MonthSection(id: k, title: its.first.map { $0.date == .distantPast ? "Unknown date" : titleFmt.string(from: $0.date) } ?? k,
                                items: its, newCount: its.filter { !status($0).isImported }.count)
        }
        flat = sections.flatMap(\.items)
    }

    // MARK: Selection & keyboard

    func click(_ id: Int, command: Bool, shift: Bool) {
        if command {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else if shift, let anchor = focused,
                  let a = flat.firstIndex(where: { $0.id == anchor }), let b = flat.firstIndex(where: { $0.id == id }) {
            selection.formUnion(flat[min(a, b)...max(a, b)].map(\.id))
        } else {
            selection = [id]
        }
        focused = id
    }

    func moveFocus(by delta: Int) {
        guard !flat.isEmpty else { return }
        let cur = focused.flatMap { f in flat.firstIndex(where: { $0.id == f }) } ?? -1
        let next = max(0, min(flat.count - 1, cur + delta))
        selection = [flat[next].id]
        focused = flat[next].id
    }

    func selectAllVisible() { selection = Set(flat.map(\.id)) }

    var selectedNew: [PhoneItem] { selection.compactMap { byId[$0] }.filter { !status($0).isImported } }

    // MARK: Memory safety

    private func handleMemory(_ event: MemoryGuard.Event) {
        Thumbnails.shared.purge()
        FileThumbs.shared.purge()
        let why: String
        switch event {
        case .pressureWarning: return            // emptying caches is enough
        case .pressureCritical: why = "Your Mac is almost out of memory"
        case .overCeiling(let used): why = "Shoebox is using \(human(Int64(used))) of memory, more than it should"
        }
        var paused: [String] = []
        if isImporting, job?.paused == false { pauseImport(); paused.append("the import") }
        if dupes.isBusy, dupes.job?.paused == false { dupes.pause(); paused.append("the duplicate cleanup") }
        guard !paused.isEmpty else { return }
        alert = "\(why), so Shoebox paused \(paused.joined(separator: " and ")). Nothing was lost. Close other apps if you can, then click Resume."
    }

    // MARK: Preview (Quick Look)

    /// A local file for the item: the copy on the drive, or a cached download from the phone.
    func localFile(for it: PhoneItem, _ done: @escaping (URL?) -> Void) {
        if case .onDrive(let paths) = status(it), let u = url(forRel: paths[0]), FileManager.default.fileExists(atPath: u.path) {
            return done(u)
        }
        let dir = PreviewCache.folder.appendingPathComponent(it.key.replacingOccurrences(of: "|", with: "_"), isDirectory: true)
        let target = dir.appendingPathComponent(it.name)
        if FileManager.default.fileExists(atPath: target.path) { return done(target) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        it.file.download(to: dir, as: it.name) { saved, err in
            DispatchQueue.main.async { done(err == nil ? dir.appendingPathComponent(saved ?? it.name) : nil) }
            DispatchQueue.global(qos: .utility).async { PreviewCache.trim() }
        }
    }

    func preview(_ id: Int? = nil) {
        guard let id = id ?? focused, let it = byId[id] else { return }
        if previewURL != nil { previewURL = nil; return }
        previewLoading = it.name
        localFile(for: it) { url in
            self.previewLoading = nil
            self.previewURL = url
        }
    }

    func openInDefaultApp(_ id: Int) {
        guard let it = byId[id] else { return }
        localFile(for: it) { url in if let url { NSWorkspace.shared.open(url) } }
    }

    // MARK: Import

    func importAllNew() { enqueue(items.filter { !status($0).isImported }, into: nil) }
    func importSelected() { enqueue(selectedNew, into: nil) }
    func importMonth(_ s: MonthSection) { enqueue(s.items.filter { !status($0).isImported }, into: nil) }

    /// folder: a path relative to the destination (drop target), or nil for the dated default.
    func enqueue(_ list: [PhoneItem], into folder: String?) {
        let fresh = list.filter { live[$0.id] != .queued && live[$0.id] != .importing }
        guard !fresh.isEmpty, let root = driveURL else { return }
        // Safety: make sure the destination is writable and has room before copying anything.
        guard FileManager.default.isWritableFile(atPath: root.path) else {
            alert = "Can't write to \(driveName). Check that it isn't read-only and that Shoebox has access to it (System Settings → Privacy & Security → Files and Folders)."
            return
        }
        let needed = fresh.reduce(Int64(0)) { $0 + $1.size } + queue.reduce(Int64(0)) { $0 + $1.0.size }
        let cap = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = max(Int64(cap?.volumeAvailableCapacityForImportantUsage ?? 0), Int64(cap?.volumeAvailableCapacity ?? 0))
        if free > 0 && needed + 200_000_000 > free {
            alert = "Not enough space on \(driveName): this import needs \(human(needed)) but only \(human(free)) is free."
            return
        }
        for it in fresh { live[it.id] = .queued }
        queue.append(contentsOf: fresh.sorted { $0.date < $1.date }.map { ($0, folder) })
        let bytes = fresh.reduce(Int64(0)) { $0 + $1.size }
        if var j = job, !j.finished {
            j.total += fresh.count; j.bytesTotal += bytes; job = j
        } else {
            stopRequested = false
            job = ImportJob(total: fresh.count, bytesTotal: bytes)
            jobImported = []
            // Keep the Mac awake (display may sleep) until the import finishes.
            sleepActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                                  reason: "Importing photos from iPhone")
            if notifyWhenDone { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
            next()
        }
        rebuild()
    }

    /// Lets the file being copied finish, then waits. Nothing is half-copied while paused.
    func pauseImport() {
        guard isImporting, job?.paused == false else { return }
        job?.paused = true
        if current == nil { job?.currentName = "" }
    }

    func resumeImport() {
        guard isImporting, job?.paused == true else { return }
        job?.paused = false
        if current == nil { next() }
    }

    func stop() {
        job?.paused = false
        stopRequested = true
        for (it, _) in queue { live[it.id] = nil }
        queue.removeAll()
        rebuild()
    }

    /// Ends the import right away (the source or destination went away). The item being copied is
    /// abandoned: its partial download stays in tmp and is cleared next time. Nothing half-copied is
    /// ever recorded as imported.
    func abort(_ reason: String) {
        guard isImporting else { return }
        stop()
        progressObs = nil
        if let c = current { live[c.item.id] = nil; current = nil }
        job?.interruption = reason
        alert = reason
        finishJob()
    }

    private func next() {
        guard !stopRequested, !queue.isEmpty, let root = driveURL else { return finishJob() }
        if job?.paused == true { job?.currentName = ""; job?.currentFraction = 0; return }   // resumeImport() continues
        guard FileManager.default.fileExists(atPath: root.path) else {
            return abort("\(driveName) isn't available any more. Files already copied are safe.")
        }
        let (it, folder) = queue.removeFirst()
        // Same file (name + size) already copied earlier in this batch: nothing to do.
        if let p = onDrive[it.key], !p.isEmpty {
            live[it.id] = nil
            job?.skipped += 1; job?.bytesDone += it.size
            return next()
        }
        live[it.id] = .importing
        job?.currentName = it.name; job?.currentFraction = 0; job?.currentSize = it.size
        NSApp.dockTile.badgeLabel = "\(max(0, (job?.total ?? 0) - (job?.done ?? 0) - (job?.skipped ?? 0) - (job?.failed ?? 0)))"
        let tmp = root.appendingPathComponent(".iphone-import/tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let token = UUID()
        current = (it, token)
        let prog = it.file.download(to: tmp, as: it.name) { saved, error in
            DispatchQueue.main.async {
                // Ignore a late callback for an import that was already aborted.
                guard self.current?.token == token else { return }
                self.current = nil
                self.finishOne(it, folder: folder, tmp: tmp.appendingPathComponent(saved ?? it.name), error: error)
            }
        }
        progressObs = prog?.observe(\.fractionCompleted) { [weak self] p, _ in
            let f = p.fractionCompleted
            DispatchQueue.main.async { self?.job?.currentFraction = f }
        }
    }

    private func finishJob() {
        guard var j = job, !j.finished else { return }
        j.finished = true; j.currentName = ""
        job = j
        if let a = sleepActivity { ProcessInfo.processInfo.endActivity(a); sleepActivity = nil }
        NSApp.dockTile.badgeLabel = nil
        if let root = driveURL { try? FileManager.default.removeItem(at: root.appendingPathComponent(".iphone-import/tmp")) }
        rebuild()
        if notifyWhenDone && !NSApp.isActive {
            let c = UNMutableNotificationContent()
            c.title = j.interruption != nil ? "Import stopped" : j.failed > 0 ? "Import finished with \(j.failed) problem(s)" : "Import complete"
            c.body = "\(j.done.formatted()) item(s), \(human(j.bytesDone)), copied to \(driveName)."
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        organize.organizeImported(jobImported)
        jobImported = []
    }

    private func finishOne(_ it: PhoneItem, folder: String?, tmp: URL, error: Error?) {
        progressObs = nil
        defer { next() }
        let fm = FileManager.default
        func failed(_ msg: String) { live[it.id] = .failed(msg); job?.failed += 1; try? fm.removeItem(at: tmp) }
        if let error { return failed(error.localizedDescription) }
        guard let r = driveURL, FileManager.default.fileExists(atPath: r.path) else {
            try? fm.removeItem(at: tmp)
            return abort("\(driveName) was disconnected. Files already copied are safe.")
        }
        let got = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? Int64) ?? -1
        guard got == it.size else { return failed("Incomplete copy (\(human(got)) of \(human(it.size)))") }
        guard let root = driveURL else { return failed("Destination disconnected") }
        let rel = folder ?? ImportPaths.relativeFolder(for: it.date, base: destFolder, layout: layout)
        do {
            let dir = rel.isEmpty ? root : root.appendingPathComponent(rel, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let target: URL
            if photoFormat == .jpeg && PhotoConverter.convertible.contains(it.ext.uppercased()) {
                let jpgName = (it.name as NSString).deletingPathExtension + ".JPG"
                target = ImportPaths.uniqueTarget(in: dir, name: jpgName)
                try PhotoConverter.toJPEGSafely(tmp, target, staging: tmp.deletingLastPathComponent(), quality: 1.0)
                try? fm.removeItem(at: tmp)
            } else {
                target = ImportPaths.uniqueTarget(in: dir, name: it.name)   // never overwrites
                try fm.moveItem(at: tmp, to: target)
            }
            if it.date != .distantPast {
                try? fm.setAttributes([.modificationDate: it.date, .creationDate: it.date], ofItemAtPath: target.path)
            }
            let relPath = rel.isEmpty ? target.lastPathComponent : "\(rel)/\(target.lastPathComponent)"
            try Ledger(root: root).append(key: it.key, relPath: relPath)
            ledgerMap[it.key] = relPath
            jobImported.append(relPath)
            knownPaths.insert(relPath)
            if target.lastPathComponent.uppercased() == it.name.uppercased() {   // exact original: findable by name + size
                onDrive[it.key, default: []].append(relPath)
                sessionAdds[it.key] = relPath
            }
            live[it.id] = nil
            job?.done += 1
            job?.bytesDone += it.size
        } catch {
            failed(error.localizedDescription)
        }
        if (job?.done ?? 0) % 10 == 0 || queue.isEmpty { rebuild() }
    }

    // MARK: Finder

    func url(forRel rel: String) -> URL? { driveURL?.appendingPathComponent(rel) }

    func reveal(_ rels: [String]) {
        let urls = rels.compactMap { url(forRel: $0) }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func revealFolder(_ name: String) {
        if let u = name.isEmpty ? driveURL : url(forRel: name) { NSWorkspace.shared.open(u) }
    }

    // MARK: Drag & drop

    /// Drag out to Finder: imported items hand over the drive file; new items are copied
    /// from the phone on demand. Inside the app, the item ids travel as text.
    func dragProvider(for it: PhoneItem) -> NSItemProvider {
        let ids = selection.contains(it.id) ? selection : [it.id]
        let p = NSItemProvider()
        p.suggestedName = it.name
        p.registerObject(ids.map(String.init).joined(separator: ",") as NSString, visibility: .ownProcess)
        let type = UTType(filenameExtension: it.ext) ?? .data
        p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            DispatchQueue.main.async {
                self.localFile(for: it) { url in done(url, false, url == nil ? CocoaError(.fileReadUnknown) : nil) }
            }
            return nil
        }
        return p
    }

    func handleDrop(_ providers: [NSItemProvider], into folder: String) -> Bool {
        guard let p = providers.first, p.canLoadObject(ofClass: NSString.self) else { return false }
        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String else { return }
            let ids = s.split(separator: ",").compactMap { Int($0) }
            DispatchQueue.main.async {
                self.enqueue(ids.compactMap { self.byId[$0] }.filter { !self.status($0).isImported }, into: folder)
            }
        }
        return true
    }
}
