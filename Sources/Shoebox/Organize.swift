import SwiftUI
import AppKit

// MARK: - Model

enum OrganizePhase: Equatable {
    case idle
    case reading(done: Int, total: Int)
    case naming(done: Int, total: Int)
    case ready
    case moving(done: Int, total: Int)
    case finished(String, ok: Bool)
}

/// A folder of the preview: one date folder in a target, with what will land in it.
struct PreviewFolder: Identifiable {
    let id: String              // target + date folder path
    let root: String            // the target it's in ("" = top of the drive)
    let year: String
    let title: String
    var counts: [OrganizeCategory: Int] = [:]
    var samples: [String] = []  // source paths, for thumbnails
    var total: Int { counts.values.reduce(0, +) }
}

/// How a chosen or excluded folder looks in the list.
enum FolderStatus: Equatable {
    case ok, missing, protected, inside(String)
}

final class OrganizeModel: ObservableObject {
    unowned let app: AppModel

    @Published var options: OrganizeOptions { didSet { saveOptions(); if oldValue != options { optionsChanged(from: oldValue) } } }
    /// What to organize on the current drive. Saved per drive.
    @Published var scope = OrganizeScope() { didSet { saveDrive(); if oldValue != scope { invalidate() } } }
    @Published var autoAfterImport: Bool { didSet { UserDefaults.standard.set(autoAfterImport, forKey: "organizeAfterImport") } }
    /// A short message for the user (a folder that couldn't be used).
    @Published var notice: String?

    @Published private(set) var topFolders: [String] = []
    @Published private(set) var phase: OrganizePhase = .idle
    @Published private(set) var moves: [OrganizeMove] = []
    @Published private(set) var preview: [PreviewFolder] = []
    @Published private(set) var inPlace = 0
    @Published private(set) var skipped = 0
    @Published private(set) var canUndo = false

    private var infos: [MediaInfo] = []
    private var cancelled = false
    private var generation = 0
    private var loadedDrive: String?
    private var loading = false

    var isBusy: Bool {
        switch phase { case .reading, .naming, .moving: return true; default: return false }
    }

    init(app: AppModel) {
        self.app = app
        let ud = UserDefaults.standard
        var o = OrganizeOptions()
        o.targetFolder = ud.string(forKey: "organizeTarget") ?? o.targetFolder
        o.layout = FolderLayout.saved(ud.string(forKey: "organizeLayout"))
        o.splitByType = ud.object(forKey: "organizeSplit") as? Bool ?? true
        o.groupMinFaces = ud.object(forKey: "organizeGroupFaces") as? Int ?? 3
        o.placeNames = ud.object(forKey: "organizePlaces") as? Bool ?? true
        o.skipHomePlace = ud.object(forKey: "organizeSkipHome") as? Bool ?? true
        options = o
        autoAfterImport = ud.bool(forKey: "organizeAfterImport")
    }

    private func saveOptions() {
        let ud = UserDefaults.standard
        ud.set(options.targetFolder, forKey: "organizeTarget")
        ud.set(options.layout.rawValue, forKey: "organizeLayout")
        ud.set(options.splitByType, forKey: "organizeSplit")
        ud.set(options.groupMinFaces, forKey: "organizeGroupFaces")
        ud.set(options.placeNames, forKey: "organizePlaces")
        ud.set(options.skipHomePlace, forKey: "organizeSkipHome")
        saveDrive()
    }

    // MARK: Per-drive choice (what to organize and where it goes)

    private struct DriveChoice: Codable {
        var scope: OrganizeScope
        var destination: OrganizeDestination
        var target: String
    }

    private func driveKey(_ path: String) -> String { "organizeDrive:" + path }

    private func saveDrive() {
        guard !loading, let d = loadedDrive,
              let data = try? JSONEncoder().encode(DriveChoice(scope: scope, destination: options.destination, target: options.targetFolder))
        else { return }
        UserDefaults.standard.set(data, forKey: driveKey(d))
    }

    private func loadDrive(_ root: URL) {
        let ud = UserDefaults.standard
        loading = true
        defer { loading = false; loadedDrive = root.path; saveDrive() }
        if let data = ud.data(forKey: driveKey(root.path)), let c = try? JSONDecoder().decode(DriveChoice.self, from: data) {
            scope = c.scope
            options.destination = c.destination
            options.targetFolder = c.target
            return
        }
        // First time on this drive: the import folder and loose files, into one folder.
        var sc = OrganizeScope()
        let fm = FileManager.default
        func isDir(_ rel: String) -> Bool {
            var d: ObjCBool = false
            return fm.fileExists(atPath: root.appendingPathComponent(rel).path, isDirectory: &d) && d.boolValue
        }
        if let old = ud.stringArray(forKey: "organizeSources") {       // choice from an earlier version
            sc.folders = old.filter { !$0.isEmpty && isDir($0) }.sorted()
            sc.includeLoose = old.contains("")
        } else if let dest = OrganizePlanner.cleanPath(app.destFolder), !dest.isEmpty, isDir(dest) {
            sc.folders = [dest]
        }
        scope = sc
        options.destination = .oneFolder
        options.targetFolder = ud.string(forKey: "organizeTarget") ?? OrganizeOptions().targetFolder
    }

    private var root: URL? { app.driveURL }
    private var protected: Set<String> { app.dupes.protected }
    var totalToMove: Int { moves.count }

    /// The folders being organized, as the planner sees them ("" = loose files at the top).
    private var planRoots: [String] {
        (scope.entireDrive ? [] : scope.folders.compactMap(OrganizePlanner.cleanPath).filter { !$0.isEmpty })
            + (scope.includeLoose ? [""] : [])
    }

    /// Folders never removed when emptied: the chosen folders and every target.
    private var keepFolders: Set<String> {
        Set(planRoots + OrganizePlanner.targetRoots(options: options, roots: planRoots)).subtracting([""])
    }

    /// The target folder, tidied; nil if it isn't a usable path.
    var targetPath: String? {
        guard let t = OrganizePlanner.cleanPath(options.targetFolder), !t.isEmpty else { return nil }
        return t
    }

    private func firstComponent(_ rel: String) -> String { rel.split(separator: "/").first.map(String.init) ?? "" }

    /// Why Preview can't run right now, in plain words. Nil = ready.
    var blocker: String? {
        guard root != nil else { return "Choose a destination drive or folder first." }
        if !scope.entireDrive {
            let usable = scope.folders.filter { let st = status(of: $0); return st != .missing && st != .protected }
            let loose = scope.includeLoose && !protected.contains("")
            if usable.isEmpty && !loose {
                return scope.folders.isEmpty && !scope.includeLoose
                    ? "Add a folder to organize, or turn on loose files."
                    : "None of the chosen folders can be organized (they're missing or protected)."
            }
        }
        if options.destination == .inPlace && scope.entireDrive {
            return "“Inside each chosen folder” needs specific folders. Choose Specific Folders, or another place for the results."
        }
        return destinationProblem
    }

    /// Why the results can't go where they're set to go. Nil = fine.
    var destinationProblem: String? {
        guard let root else { return "Choose a destination drive or folder first." }
        switch options.destination {
        case .oneFolder:
            guard let t = targetPath else { return "Name the folder the results go into." }
            if protected.contains(firstComponent(t)) { return "“\(t)” is protected in Duplicates, so nothing can be moved into it." }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(t).path, isDirectory: &isDir), !isDir.boolValue {
                return "“\(t)” is a file, not a folder."
            }
        default: break
        }
        return nil
    }

    func status(of rel: String) -> FolderStatus {
        guard let root else { return .missing }
        if protected.contains(firstComponent(rel)) { return .protected }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(rel).path, isDirectory: &isDir), isDir.boolValue else { return .missing }
        let list = scope.entireDrive ? scope.excluded : scope.folders
        if let outer = list.filter({ $0 != rel && OrganizePlanner.isInside(rel, $0) }).min(by: { $0.count < $1.count }) { return .inside(outer) }
        return .ok
    }

    // MARK: Folders

    func refresh() {
        guard let root else { topFolders = []; loadedDrive = nil; phase = .idle; return }
        topFolders = OrganizeScanner.topLevelFolders(root: root)
        if loadedDrive != root.path { invalidate(); loadDrive(root) }
        canUndo = Organizer(root: root).canUndo
    }

    /// A folder's path relative to the drive: "" for the drive itself, nil if it's somewhere else.
    func relativePath(_ url: URL) -> String? {
        guard let root else { return nil }
        let r = root.standardizedFileURL.resolvingSymlinksInPath().path
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        if p == r { return "" }
        let base = r.hasSuffix("/") ? r : r + "/"
        return p.hasPrefix(base) ? String(p.dropFirst(base.count)) : nil
    }

    /// Checks folders picked in Finder or the Open panel. Returns usable relative paths; explains the rest.
    private func usableFolders(_ urls: [URL], verb: String) -> [String] {
        var ok = [String](), problems = [String]()
        for u in urls {
            let name = u.lastPathComponent
            guard (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                problems.append("“\(name)” is a file. Only folders can be \(verb)."); continue
            }
            guard let rel = relativePath(u) else {
                problems.append("“\(name)” isn't on \(app.driveName). Only folders on \(app.driveName) can be \(verb)."); continue
            }
            if rel.isEmpty { problems.append("That's all of \(app.driveName). Choose Entire Drive instead."); continue }
            if rel.split(separator: "/").contains(where: { OrganizeScanner.isSkippedFolder(String($0)) }) {
                problems.append("“\(name)” is a system or app folder and is always skipped."); continue
            }
            if protected.contains(firstComponent(rel)) {
                problems.append("“\(rel)” is protected in Duplicates, so it's never organized."); continue
            }
            ok.append(rel)
        }
        if !problems.isEmpty { notice = problems.joined(separator: "\n") }
        return ok
    }

    func addFolders(_ urls: [URL]) {
        let new = usableFolders(urls, verb: "organized").filter { !scope.folders.contains($0) }
        if !new.isEmpty { scope.folders = (scope.folders + new).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    }

    func excludeFolders(_ urls: [URL]) {
        let new = usableFolders(urls, verb: "excluded").filter { !scope.excluded.contains($0) }
        if !new.isEmpty { scope.excluded = (scope.excluded + new).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    }

    func removeFolder(_ rel: String) { scope.folders.removeAll { $0 == rel } }
    func removeExcluded(_ rel: String) { scope.excluded.removeAll { $0 == rel } }

    func toggleTopFolder(_ name: String) {
        if scope.entireDrive {
            if scope.excluded.contains(name) { removeExcluded(name) } else { scope.excluded = (scope.excluded + [name]).sorted() }
        } else {
            if scope.folders.contains(name) { removeFolder(name) } else { scope.folders = (scope.folders + [name]).sorted() }
        }
    }

    private func openPanel(multiple: Bool, create: Bool, prompt: String, message: String, done: @escaping ([URL]) -> Void) {
        guard let root else { return }
        let p = NSOpenPanel()
        p.directoryURL = root
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.allowsMultipleSelection = multiple
        p.canCreateDirectories = create
        p.prompt = prompt
        p.message = message
        p.begin { if $0 == .OK { done(p.urls) } }
    }

    func chooseFolders() {
        openPanel(multiple: true, create: false, prompt: "Add",
                  message: "Choose folders on \(app.driveName) to organize. Hold ⌘ to choose more than one.") { self.addFolders($0) }
    }

    func chooseExcluded() {
        openPanel(multiple: true, create: false, prompt: "Exclude",
                  message: "Choose folders on \(app.driveName) to leave alone.") { self.excludeFolders($0) }
    }

    func chooseTarget() {
        openPanel(multiple: false, create: true, prompt: "Choose",
                  message: "Choose or create the folder on \(app.driveName) that organized photos and videos go into.") { urls in
            guard let u = urls.first else { return }
            guard let rel = self.relativePath(u) else {
                self.notice = "“\(u.lastPathComponent)” isn't on \(self.app.driveName). The folder must be on the drive you're organizing."
                return
            }
            if rel.isEmpty { self.options.destination = .driveTop; return }
            if self.protected.contains(self.firstComponent(rel)) {
                self.notice = "“\(rel)” is protected in Duplicates, so nothing can be moved into it."
                return
            }
            self.options.targetFolder = rel
        }
    }

    private func invalidate() {
        guard !isBusy else { return }
        generation += 1
        infos = []; moves = []; preview = []
        if case .finished = phase { return }
        phase = .idle
    }

    private func optionsChanged(from old: OrganizeOptions) {
        guard !isBusy, !infos.isEmpty else { return }
        if old.destination != options.destination || old.targetFolder != options.targetFolder { return relist() }
        if options.groupMinFaces != old.groupMinFaces && options.splitByType && infos.contains(where: { $0.kind == .photo && $0.faces < 0 }) {
            return invalidate()
        }
        if options.placeNames && !old.placeNames { return namePlacesThenPlan(generation) }
        replan()
    }

    /// Where results go changed: the list of files can change too (a target's own folders are left alone),
    /// so list again. If every file was read already, re-plan at once; otherwise read the new ones.
    private func relist() {
        guard let root, blocker == nil else { return invalidate() }
        generation += 1
        let gen = generation, scope = scope, options = options, prot = protected
        DispatchQueue.global(qos: .userInitiated).async {
            let (files, skipped) = OrganizeScanner.candidates(root: root, scope: scope, options: options, protected: prot)
            DispatchQueue.main.async {
                guard gen == self.generation, !self.isBusy else { return }
                let have = Dictionary(self.infos.map { ($0.rel, $0) }, uniquingKeysWith: { a, _ in a })
                if files.allSatisfy({ have[$0] != nil }) {
                    self.infos = files.compactMap { have[$0] }
                    self.skipped = skipped
                    self.replan()
                } else {
                    self.scan()
                }
            }
        }
    }

    // MARK: Scan → plan

    func scan() { scan(only: nil, thenOrganize: false) }

    /// Reads every candidate (date, place, faces), looks up place names, then builds the plan.
    /// `only`: organize just these files (used right after an import).
    private func scan(only: [String]?, thenOrganize: Bool) {
        guard let root, !isBusy, (only == nil ? blocker : destinationProblem) == nil else { return }
        generation += 1
        let gen = generation
        cancelled = false
        phase = .reading(done: 0, total: 0)
        let faces = options.splitByType
        let scope = scope, options = options, prot = protected
        DispatchQueue.global(qos: .userInitiated).async {
            let (files, skipped) = only.map { ($0.filter(isOrganizable), 0) }
                ?? OrganizeScanner.candidates(root: root, scope: scope, options: options, protected: prot)
            let cache = MediaInfoCache(root: root)
            var results = [MediaInfo?](repeating: nil, count: files.count)
            let lock = NSLock()
            var done = 0, last = Date.distantPast
            DispatchQueue.main.async { if gen == self.generation { self.phase = .reading(done: 0, total: files.count) } }
            // A few readers at a time: external drives (especially spinning ones) slow down with more.
            boundedConcurrentForEach(files.count, workers: 3) { i in
                if self.cancelled { return }
                let url = root.appendingPathComponent(files[i])
                let key = MediaInfoCache.key(url)
                var info = key.flatMap { cache.get($0, faces: faces) }
                    ?? MediaInspector.inspect(url, rel: files[i], detectFaces: faces)
                info.rel = files[i]
                if let key { cache.set(key, info) }
                lock.lock()
                results[i] = info; done += 1
                let n = done, now = Date()
                let tick = now.timeIntervalSince(last) > 0.15
                if tick { last = now }
                lock.unlock()
                if tick { DispatchQueue.main.async { if gen == self.generation { self.phase = .reading(done: n, total: files.count) } } }
            }
            cache.save()
            DispatchQueue.main.async {
                guard gen == self.generation, !self.cancelled else { if gen == self.generation { self.phase = .idle }; return }
                self.infos = results.compactMap { $0 }
                self.skipped = skipped
                self.namePlacesThenPlan(gen, thenOrganize: thenOrganize)
            }
        }
    }

    private func namePlacesThenPlan(_ gen: Int, thenOrganize: Bool = false) {
        guard let root else { return }
        let namer = PlaceNamer(root: root)
        let missing = options.placeNames ? namer.missing(infos) : []
        guard !missing.isEmpty else { replan(); if thenOrganize { organize() }; return }
        phase = .naming(done: 0, total: missing.count)
        Task {
            await namer.lookUp(missing, progress: { n in
                DispatchQueue.main.async { if gen == self.generation { self.phase = .naming(done: n, total: missing.count) } }
            }, cancelled: { self.cancelled })
            await MainActor.run {
                guard gen == self.generation else { return }
                self.replan()
                if thenOrganize { self.organize() }
            }
        }
    }

    /// Date folders already in each target, keyed by target, then by date path ("2026/2026-05").
    private func existingFolders(root: URL) -> [String: [String: String]] {
        let fm = FileManager.default
        func list(_ u: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).filter { !$0.hasPrefix(".") } }
        var all = [String: [String: String]]()
        for t in OrganizePlanner.targetRoots(options: options, roots: planRoots) {
            let target = t.isEmpty ? root : root.appendingPathComponent(t, isDirectory: true)
            var out = [String: String]()
            switch options.layout {
            case .flat: break
            case .month:
                for n in list(target) where n.count >= 7 && n.range(of: #"^\d{4}-\d{2}"#, options: .regularExpression) != nil {
                    out[String(n.prefix(7))] = out[String(n.prefix(7))] ?? n
                }
            case .yearMonth, .yearDay:
                let len = options.layout == .yearMonth ? 7 : 10
                for y in list(target) where y.count == 4 && Int(y) != nil {
                    for n in list(target.appendingPathComponent(y)) where n.count >= len && n.hasPrefix(y) {
                        let k = "\(y)/\(n.prefix(len))"
                        out[k] = out[k] ?? "\(y)/\(n)"
                    }
                }
            }
            all[t] = out
        }
        return all
    }

    func replan() {
        guard let root else { return }
        let places = PlaceNamer(root: root).names
        let fm = FileManager.default
        let homeKey = "organizeHome:" + root.path
        if let h = OrganizePlanner.homePlace(infos, places: places) { UserDefaults.standard.set(h, forKey: homeKey) }
        moves = OrganizePlanner.plan(infos, places: places, options: options, roots: planRoots,
                                     existingFolders: existingFolders(root: root),
                                     knownHome: UserDefaults.standard.string(forKey: homeKey),
                                     exists: { fm.fileExists(atPath: root.appendingPathComponent($0).path) })
        inPlace = infos.count - moves.count
        buildPreview()
        phase = .ready
    }

    private func buildPreview() {
        let roots = planRoots
        var byFolder = [String: PreviewFolder]()
        for m in moves {
            let t = OrganizePlanner.targetRoot(for: m.from, options: options, roots: roots)
            var rel = t.isEmpty ? m.to : String(m.to.dropFirst(t.count + 1))
            rel = (rel as NSString).deletingLastPathComponent
            var cat = OrganizeCategory.photos
            if options.splitByType, let c = OrganizeCategory(rawValue: (rel as NSString).lastPathComponent) {
                cat = c; rel = (rel as NSString).deletingLastPathComponent
            }
            let parts = rel.split(separator: "/").map(String.init)
            let key = t + "\n" + rel
            var f = byFolder[key] ?? PreviewFolder(id: key, root: t, year: parts.first ?? "",
                                                  title: parts.last ?? displayName(ofTarget: t))
            f.counts[cat, default: 0] += 1
            if f.samples.count < 6, !sidecarExts.contains((m.from as NSString).pathExtension.uppercased()) { f.samples.append(m.from) }
            byFolder[key] = f
        }
        preview = byFolder.values.sorted { a, b in
            a.root != b.root ? a.root.localizedStandardCompare(b.root) == .orderedAscending
                             : a.id.localizedStandardCompare(b.id) == .orderedDescending
        }
    }

    func displayName(ofTarget t: String) -> String { t.isEmpty ? app.driveName : t }

    /// Where results go, in words: "into “Photos & Videos”", "at the top of One Touch", "inside each chosen folder".
    var destinationPhrase: String {
        switch options.destination {
        case .oneFolder: return "into “\(targetPath ?? options.targetFolder)”"
        case .driveTop: return "into year folders at the top of \(app.driveName)"
        case .inPlace: return "inside each chosen folder"
        }
    }

    /// What's being organized, in words.
    var scopePhrase: String {
        if scope.entireDrive {
            let n = scope.excluded.count
            return "everything on \(app.driveName)" + (n > 0 ? " except \(n) folder\(n == 1 ? "" : "s")" : "")
        }
        var bits = [String]()
        switch scope.folders.count {
        case 0: break
        case 1: bits.append("“\(scope.folders[0])”")
        default: bits.append("\(scope.folders.count) folders")
        }
        if scope.includeLoose { bits.append("loose files") }
        return bits.joined(separator: " and ")
    }

    // MARK: Move / undo

    func organize() {
        guard let root, !moves.isEmpty, !isBusy else { return }
        let plan = moves
        let keep = keepFolders
        let phrase = destinationPhrase
        cancelled = false
        phase = .moving(done: 0, total: plan.count)
        DispatchQueue.global(qos: .userInitiated).async {
            var last = Date.distantPast
            let r = Organizer(root: root, keep: keep).run(plan, progress: { n, _ in
                guard Date().timeIntervalSince(last) > 0.15 || n == plan.count else { return }
                last = Date()
                DispatchQueue.main.async { self.phase = .moving(done: n, total: plan.count) }
            }, cancelled: { self.cancelled })
            DispatchQueue.main.async {
                var msg = "Organized \(r.moved.formatted()) file\(r.moved == 1 ? "" : "s") \(phrase)."
                if r.errors > 0 { msg += " \(r.errors) couldn't be moved and were left where they were." }
                if self.cancelled { msg = "Stopped. " + msg }
                self.infos = []; self.moves = []; self.preview = []
                self.phase = .finished(msg, ok: r.errors == 0)
                self.refresh()
                self.app.rescan()
            }
        }
    }

    func stop() { cancelled = true }

    func undo() {
        guard let root, !isBusy else { return }
        let keep = keepFolders
        phase = .moving(done: 0, total: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let n = Organizer(root: root, keep: keep).undoLast()
            DispatchQueue.main.async {
                self.infos = []; self.moves = []; self.preview = []
                self.phase = .finished("Put back \(n.formatted()) file\(n == 1 ? "" : "s") where \(n == 1 ? "it was" : "they were").", ok: true)
                self.refresh()
                self.app.rescan()
            }
        }
    }

    /// Called when an import finishes and “Organize new imports” is on.
    func organizeImported(_ rels: [String]) {
        guard autoAfterImport, !rels.isEmpty, !isBusy else { return }
        if loadedDrive != root?.path { refresh() }      // the Organize screen may never have been opened
        guard destinationProblem == nil else { return }
        scan(only: rels, thenOrganize: true)
    }

    func revealTarget() {
        guard let root else { return }
        var u = root
        switch options.destination {
        case .oneFolder: if let t = targetPath { u = root.appendingPathComponent(t) }
        case .driveTop: break
        case .inPlace: if let f = planRoots.first(where: { !$0.isEmpty }) { u = root.appendingPathComponent(f) }
        }
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: u.path) ? u : root)
    }
}

// MARK: - View

struct OrganizeView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: OrganizeModel
    @State private var confirm = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                OrganizeSettings(model: model)
                    .frame(width: 340)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { model.refresh() }
        .onChange(of: app.drivePath) { model.refresh() }
        .confirmationDialog("Organize \(model.totalToMove.formatted()) files?", isPresented: $confirm) {
            Button("Organize") { model.organize() }
        } message: {
            Text("They move \(model.destinationPhrase) on \(app.driveName). Nothing is overwritten or deleted, and you can undo this.")
        }
        .alert("Can't use that folder", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK") { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.title3.weight(.semibold)).lineLimit(1)
                Text(subline).foregroundStyle(.secondary).font(.callout).lineLimit(2).truncationMode(.middle)
            }
            .layoutPriority(1)
            Spacer()
            if model.canUndo && !model.isBusy {
                Button { model.undo() } label: { Label("Undo Last Organize", systemImage: "arrow.uturn.backward") }
                    .help("Puts every file from the last organize back where it was")
            }
            switch model.phase {
            case .reading, .naming, .moving:
                Button("Stop", role: .cancel) { model.stop() }
                    .keyboardShortcut(.cancelAction)
                    .help("Stop (Esc). Files already moved stay moved and can be undone.")
            case .ready where model.totalToMove > 0:
                Button("Preview Again") { model.scan() }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .help("Read the chosen folders again (⌥⌘R)")
                Button { confirm = true } label: { Label("Organize \(model.totalToMove.formatted()) Files", systemImage: "wand.and.stars") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Move the files shown in the preview (⌘↩)")
            default:
                Button { model.scan() } label: { Label("Preview Changes", systemImage: "eye") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.blocker != nil)
                    .help(model.blocker ?? "Show what would move (⌘↩). Nothing moves until you confirm.")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.bar)
    }

    private var headline: String {
        switch model.phase {
        case .idle, .finished: return "Organize \(app.driveName)"
        case .reading: return "Reading dates, places and faces…"
        case .naming: return "Looking up place names…"
        case .moving: return "Organizing…"
        case .ready: return model.totalToMove == 0 ? "Everything is already organized" : "\(model.totalToMove.formatted()) files will move"
        }
    }

    private var subline: String {
        switch model.phase {
        case .idle:
            if model.blocker != nil { return "Choose what to organize and where it goes, then preview." }
            return "Organize \(model.scopePhrase) \(model.destinationPhrase). Nothing moves until you confirm."
        case .reading(let d, let t): return t == 0 ? "Finding files…" : "\(d.formatted()) of \(t.formatted()) files"
        case .naming(let d, let t): return "\(d.formatted()) of \(t.formatted()) areas"
        case .moving(let d, let t): return t == 0 ? "Putting files back…" : "\(d.formatted()) of \(t.formatted()) files"
        case .ready:
            var s = "\(model.destinationPhrase.prefix(1).uppercased() + model.destinationPhrase.dropFirst()), \(model.preview.count.formatted()) folder\(model.preview.count == 1 ? "" : "s")"
            if model.inPlace > 0 { s += " · \(model.inPlace.formatted()) already in place" }
            if model.skipped > 0 { s += " · \(model.skipped.formatted()) other files left alone" }
            return s
        case .finished(let m, _): return m
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .reading(let d, let t), .naming(let d, let t), .moving(let d, let t):
            VStack(spacing: 14) {
                if t > 0 { ProgressView(value: Double(d), total: Double(t)).frame(maxWidth: 360) } else { ProgressView() }
                Text(progressNote).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                Text("Press Esc to stop.").font(.caption).foregroundStyle(.tertiary)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready where !model.preview.isEmpty:
            OrganizePreview(model: model)
        case .finished(let msg, let ok):
            ContentUnavailableView {
                Label(ok ? "Done" : "Done, with problems", systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ok ? .green : .orange)
            } description: { Text(msg) } actions: {
                Button("Show in Finder") { model.revealTarget() }
            }
        case .ready:
            ContentUnavailableView("Everything is already organized", systemImage: "checkmark.seal",
                                   description: Text("Every photo and video in what you chose is already where it belongs."))
        case .idle:
            if let why = model.blocker {
                ContentUnavailableView {
                    Label("Nothing to preview yet", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(why)
                } actions: {
                    if app.driveURL != nil && !model.scope.entireDrive && model.scope.folders.isEmpty {
                        Button("Add Folder…") { model.chooseFolders() }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Preview before anything moves", systemImage: "rectangle.stack.badge.person.crop")
                } description: {
                    Text("Photos and videos are sorted by the date they were taken, into one folder per \(model.options.layout == .yearDay ? "day" : "month")\(model.options.placeNames ? ", named after where they were taken" : ""). \(model.options.splitByType ? "Inside, they're split into Photos, Group photos, Videos and Screenshots." : "")")
                } actions: {
                    Button("Preview Changes") { model.scan() }
                }
            }
        }
    }

    private var progressNote: String {
        switch model.phase {
        case .reading: return "Reading each file's date and location, and counting faces on this Mac. Files read before are remembered, so the next time is quick."
        case .naming: return "Asking Apple Maps for place names, one rough area at a time. This happens once per area and is remembered on the drive."
        default: return "Moving files. Every move is logged so it can be undone."
        }
    }
}

struct OrganizeSettings: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: OrganizeModel
    @State private var dropTargeted = false
    @State private var targetDraft = ""
    @FocusState private var targetFocused: Bool

    var body: some View {
        Form {
            whatSection
            whereSection
            Section("Folders") {
                Picker("Make", selection: $model.options.layout) {
                    ForEach(FolderLayout.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Split into Photos, Group photos, Videos and Screenshots", isOn: $model.options.splitByType)
                if model.options.splitByType {
                    Stepper("Group photo: \(model.options.groupMinFaces) or more faces", value: $model.options.groupMinFaces, in: 2...10)
                }
            }
            Section {
                Toggle("Name folders after places", isOn: $model.options.placeNames)
                Toggle("Leave out home", isOn: $model.options.skipHomePlace).disabled(!model.options.placeNames)
            } header: {
                Text("Places")
            } footer: {
                Text(model.options.placeNames
                     ? "Uses each photo's location. Only a rough position per area (about 10 km) is sent to Apple Maps for its name. Faces are counted on this Mac and never leave it."
                     : "Fully offline: nothing leaves this Mac.")
            }
            Section("After each import") {
                Toggle("Organize new photos automatically", isOn: $model.autoAfterImport)
            }
        }
        .formStyle(.grouped)
        .disabled(model.isBusy)
        .safeAreaInset(edge: .bottom, spacing: 0) { examplePath }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.scope.entireDrive, !model.isBusy else { return false }
            model.addFolders(urls)
            return true
        } isTargeted: { dropTargeted = $0 && !model.scope.entireDrive }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { targetDraft = model.options.targetFolder }
        .onChange(of: model.options.targetFolder) { targetDraft = model.options.targetFolder }
        .onChange(of: targetFocused) { if !targetFocused { commitTarget() } }
    }

    // MARK: What

    @ViewBuilder private var whatSection: some View {
        Section {
            Picker("What to organize", selection: $model.scope.entireDrive) {
                Text("Specific Folders").tag(false)
                Text("Entire Drive").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("What to organize")

            if model.scope.entireDrive {
                Text("Every photo and video on \(app.driveName), except in:")
                    .foregroundStyle(.secondary)
                ForEach(Array(app.dupes.protected.filter { !$0.isEmpty }).sorted(), id: \.self) { f in
                    FolderRow(path: f, icon: "lock.fill", note: "Protected", noteHelp: "Protected in Duplicates: never moved")
                }
                ForEach(model.scope.excluded, id: \.self) { f in
                    FolderRow(path: f, icon: "nosign", note: note(for: model.status(of: f)), noteHelp: nil) { model.removeExcluded(f) }
                }
                if model.options.destination == .oneFolder, let t = model.targetPath {
                    FolderRow(path: "Your own folders in “\(t)”", icon: "folder.badge.person.crop", note: nil,
                              noteHelp: nil, help: "Only its date folders are re-sorted. Folders you made there (like Drone) stay as they are.")
                }
                FolderRow(path: "System, app and hidden folders", icon: "gearshape", note: nil, noteHelp: nil)
                HStack {
                    Button { model.chooseExcluded() } label: { Label("Exclude Folder…", systemImage: "minus.circle") }
                    Spacer()
                    topLevelMenu(title: "Top Level", chosen: model.scope.excluded)
                }
            } else {
                if model.scope.folders.isEmpty {
                    Label("No folders yet. Add one, or drag folders here from Finder.", systemImage: "arrow.down.doc")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.scope.folders, id: \.self) { f in
                    let st = model.status(of: f)
                    FolderRow(path: f, icon: icon(for: st), note: note(for: st), noteHelp: noteHelp(for: st)) { model.removeFolder(f) }
                }
                HStack {
                    Button { model.chooseFolders() } label: { Label("Add Folder…", systemImage: "plus") }
                        .help("Choose any folder on \(app.driveName). You can also drag folders here from Finder.")
                    Spacer()
                    topLevelMenu(title: "Top Level", chosen: model.scope.folders)
                }
            }

            Toggle(isOn: $model.scope.includeLoose) {
                Label("Loose files at the top of the drive", systemImage: "doc.on.doc")
            }
            .disabled(app.dupes.protected.contains(""))
            .help(app.dupes.protected.contains("") ? "The top level is protected in Duplicates" : "Photos and videos lying directly on \(app.driveName), not in a folder")
        } header: {
            Text("What to organize")
        } footer: {
            Text("Only photos and videos move. Movies (MKV, AVI, WEBM), documents and other files stay where they are.")
        }
    }

    private func topLevelMenu(title: String, chosen: [String]) -> some View {
        Menu(title) {
            if model.topFolders.isEmpty { Text("No folders on \(app.driveName)") }
            ForEach(model.topFolders, id: \.self) { f in
                let locked = app.dupes.protected.contains(f)
                Toggle(isOn: Binding(get: { chosen.contains(f) }, set: { _ in model.toggleTopFolder(f) })) {
                    Text(locked ? "\(f) (protected)" : f)
                }
                .disabled(locked)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help(model.scope.entireDrive ? "Quickly exclude a folder at the top of \(app.driveName)" : "Quickly pick a folder at the top of \(app.driveName)")
    }

    private func icon(for s: FolderStatus) -> String {
        switch s {
        case .ok, .inside: return "folder"
        case .missing: return "questionmark.folder"
        case .protected: return "lock.fill"
        }
    }

    private func note(for s: FolderStatus) -> String? {
        switch s {
        case .ok: return nil
        case .missing: return "Not found"
        case .protected: return "Protected"
        case .inside: return model.scope.entireDrive ? nil : (model.options.destination == .inPlace ? "Own folders" : "Included")
        }
    }

    private func noteHelp(for s: FolderStatus) -> String? {
        switch s {
        case .ok: return nil
        case .missing: return "This folder isn't on \(app.driveName) any more. It's skipped."
        case .protected: return "Protected in Duplicates: never moved. It's skipped."
        case .inside(let outer):
            return model.options.destination == .inPlace
                ? "Gets its own year folders, separate from “\(outer)”."
                : "Already part of “\(outer)”."
        }
    }

    // MARK: Where

    @ViewBuilder private var whereSection: some View {
        Section {
            Picker("Put organized files", selection: $model.options.destination) {
                Text("Into one folder").tag(OrganizeDestination.oneFolder)
                Text("At the top of the drive").tag(OrganizeDestination.driveTop)
                Text("Inside each chosen folder").tag(OrganizeDestination.inPlace)
                    .disabled(model.scope.entireDrive)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityLabel("Where organized files go")

            if model.options.destination == .oneFolder {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").foregroundStyle(.tint).accessibilityHidden(true)
                    TextField("Folder", text: $targetDraft, prompt: Text("Photos & Videos"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .focused($targetFocused)
                        .onSubmit(commitTarget)
                        .accessibilityLabel("Folder that organized files go into")
                        .help("A folder on \(app.driveName). Use / for a folder inside another, like Media/Photos & Videos. It's created if needed.")
                    Button("Choose…") { model.chooseTarget() }
                        .help("Pick or create a folder anywhere on \(app.driveName)")
                }
            }
            if let why = model.options.destination == .inPlace && model.scope.entireDrive
                ? "Works with specific folders only. Choose Specific Folders above, or another option."
                : model.destinationProblem {
                Label(why, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }
        } header: {
            Text("Where they go")
        } footer: {
            Text(whereFooter)
        }
    }

    private var whereFooter: String {
        switch model.options.destination {
        case .oneFolder:
            return "Folders you made inside it (like Drone) are left alone. Only its date folders are re-sorted."
        case .driveTop:
            return "Year folders go straight onto \(app.driveName). Other folders there are only touched if you chose them above."
        case .inPlace:
            return "Each chosen folder gets its own year folders. Nothing leaves the folder it's in."
        }
    }

    private func commitTarget() {
        guard targetDraft != model.options.targetFolder else { return }
        guard let clean = OrganizePlanner.cleanPath(targetDraft), !clean.isEmpty else {
            if OrganizePlanner.cleanPath(targetDraft) == nil {
                model.notice = "Use a folder on \(app.driveName), like “Photos & Videos” or “Media/Photos & Videos”. “..” and full paths aren't allowed."
            }
            targetDraft = model.options.targetFolder
            return
        }
        model.options.targetFolder = clean
        targetDraft = clean
    }

    // MARK: Example

    private var examplePath: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Example").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(example)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Example path: \(example)")
    }

    private var example: String {
        let o = model.options
        var parts = [app.driveName]
        switch o.destination {
        case .oneFolder: parts.append(model.targetPath ?? "Photos & Videos")
        case .driveTop: break
        case .inPlace: parts.append(model.scope.folders.first ?? "Trips/Japan")
        }
        let place = o.placeNames ? " - Grand Teton NP" : ""
        switch o.layout {
        case .yearMonth: parts += ["2026", "2026-05" + place]
        case .month: parts += ["2026-05" + place]
        case .yearDay: parts += ["2026", "2026-05-14" + place]
        case .flat: break
        }
        if o.splitByType { parts.append("Group photos") }
        return parts.joined(separator: "/") + "/IMG_0001.HEIC"
    }
}

/// One folder in the What-to-organize list: icon, path (truncated in the middle), a note, and a remove button.
struct FolderRow: View {
    let path: String
    let icon: String
    let note: String?
    let noteHelp: String?
    var help: String? = nil
    var onRemove: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(icon == "folder" ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(path)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(help ?? path)
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(noteHelp ?? note)
            }
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Remove from the list")
                .accessibilityLabel("Remove \(path)")
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct OrganizePreview: View {
    @ObservedObject var model: OrganizeModel

    private struct Group: Identifiable { let id: String; let title: String; let folders: [PreviewFolder] }

    private var groups: [Group] {
        var order = [String](), byKey = [String: [PreviewFolder]]()
        for f in model.preview {
            let k = f.root + "\n" + f.year
            if byKey[k] == nil { order.append(k) }
            byKey[k, default: []].append(f)
        }
        return order.map { k in
            let f = byKey[k]![0]
            let title: String
            if model.options.destination == .inPlace {
                title = [model.displayName(ofTarget: f.root), f.year].filter { !$0.isEmpty }.joined(separator: " › ")
            } else {
                title = f.year.isEmpty ? model.displayName(ofTarget: f.root) : f.year
            }
            return Group(id: k, title: title, folders: byKey[k]!)
        }
        .sorted { a, b in
            let ra = a.folders[0].root, rb = b.folders[0].root
            return ra != rb ? ra.localizedStandardCompare(rb) == .orderedAscending
                            : a.folders[0].year.localizedStandardCompare(b.folders[0].year) == .orderedDescending
        }
    }

    var body: some View {
        List {
            ForEach(groups) { g in
                Section {
                    ForEach(g.folders) { f in PreviewRow(folder: f) }
                } header: {
                    HStack {
                        Text(g.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(g.folders.reduce(0) { $0 + $1.total }.formatted()) files").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
    }
}

struct PreviewRow: View {
    @EnvironmentObject var app: AppModel
    let folder: PreviewFolder

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: -18) {
                ForEach(Array(folder.samples.prefix(4).enumerated()), id: \.offset) { i, rel in
                    Thumb(url: app.url(forRel: rel))
                        .zIndex(Double(10 - i))
                }
            }
            .frame(width: 120, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(folder.title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(OrganizeCategory.allCases.compactMap { c in
                    folder.counts[c].flatMap { $0 > 0 ? "\($0.formatted()) \(c.rawValue.lowercased())" : nil }
                }.joined(separator: "  ·  "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer()
            Text(folder.total.formatted()).font(.title3.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}

private struct Thumb: View {
    let url: URL?
    @State private var img: NSImage?
    var body: some View {
        Color(nsColor: .quaternaryLabelColor)
            .overlay { if let img { Image(nsImage: img).resizable().scaledToFill() } }
            .frame(width: 46, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
            .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
            .task(id: url) { if let url { img = await FileThumbs.shared.load(url, size: 92) } }
    }
}
