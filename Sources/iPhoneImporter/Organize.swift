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

/// A folder of the preview: one date folder in the target, with what will land in it.
struct PreviewFolder: Identifiable {
    let id: String              // its path relative to the target folder
    let year: String
    let title: String
    var counts: [OrganizeCategory: Int] = [:]
    var samples: [String] = []  // source paths, for thumbnails
    var total: Int { counts.values.reduce(0, +) }
}

final class OrganizeModel: ObservableObject {
    unowned let app: AppModel

    @Published var options: OrganizeOptions { didSet { saveOptions(); if oldValue != options { optionsChanged(from: oldValue) } } }
    @Published var selected: Set<String> { didSet { UserDefaults.standard.set(Array(selected), forKey: "organizeSources"); invalidate() } }
    @Published var autoAfterImport: Bool { didSet { UserDefaults.standard.set(autoAfterImport, forKey: "organizeAfterImport") } }

    @Published private(set) var sources: [String] = []          // top-level folders ("" = loose files at the top)
    @Published private(set) var phase: OrganizePhase = .idle
    @Published private(set) var moves: [OrganizeMove] = []
    @Published private(set) var preview: [PreviewFolder] = []
    @Published private(set) var inPlace = 0
    @Published private(set) var skipped = 0
    @Published private(set) var canUndo = false

    private var infos: [MediaInfo] = []
    private var cancelled = false
    private var generation = 0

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
        selected = Set(ud.stringArray(forKey: "organizeSources") ?? [])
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
    }

    private var root: URL? { app.driveURL }
    private var protected: Set<String> { app.dupes.protected }
    var totalToMove: Int { moves.count }

    // MARK: Sources

    func refresh() {
        guard let root else { sources = []; phase = .idle; return }
        let fm = FileManager.default
        let kids = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        sources = [""] + kids.filter { u in
            (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                && !skipDirNames.contains(u.lastPathComponent) && !skipDirExts.contains(u.pathExtension.lowercased())
        }.map(\.lastPathComponent).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if UserDefaults.standard.object(forKey: "organizeSources") == nil {
            selected = Set([""] + [app.destFolder, options.targetFolder].filter { sources.contains($0) })
        }
        canUndo = Organizer(root: root).canUndo
    }

    func toggle(_ s: String) { if selected.contains(s) { selected.remove(s) } else { selected.insert(s) } }

    private func invalidate() {
        guard !isBusy else { return }
        generation += 1
        infos = []; moves = []; preview = []
        if case .finished = phase { return }
        phase = .idle
    }

    private func optionsChanged(from old: OrganizeOptions) {
        guard !isBusy, !infos.isEmpty else { return }
        if old.targetFolder != options.targetFolder { return invalidate() }
        if options.groupMinFaces != old.groupMinFaces && options.splitByType && infos.contains(where: { $0.kind == .photo && $0.faces < 0 }) {
            return invalidate()
        }
        if options.placeNames && !old.placeNames { return namePlacesThenPlan(generation) }
        replan()
    }

    // MARK: Scan → plan

    /// Lists the files to organize: everything movable in the chosen folders. Inside the target folder only
    /// its date folders are looked at, so your own folders there (Drone, Albums…) are left alone.
    private func candidateFiles(root: URL) -> (files: [String], skipped: Int) {
        let fm = FileManager.default
        var out = [String](), skipped = 0
        for s in selected where s.isEmpty || !protected.contains(s) {
            if s.isEmpty {
                for n in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                    var isDir: ObjCBool = false
                    guard !n.hasPrefix("."), fm.fileExists(atPath: root.appendingPathComponent(n).path, isDirectory: &isDir), !isDir.boolValue else { continue }
                    if isOrganizable(n) { out.append(n) } else { skipped += 1 }
                }
                continue
            }
            var stack = [s]
            while let rel = stack.popLast() {
                let url = root.appendingPathComponent(rel, isDirectory: true)
                guard let kids = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                             options: [.skipsHiddenFiles]) else { continue }
                for k in kids {
                    let v = try? k.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if v?.isSymbolicLink == true { continue }
                    let name = k.lastPathComponent, childRel = "\(rel)/\(name)"
                    if v?.isDirectory == true {
                        if skipDirNames.contains(name) || skipDirExts.contains(k.pathExtension.lowercased()) { continue }
                        if rel == options.targetFolder && !isDateFolder(name) { continue }
                        stack.append(childRel)
                    } else if isOrganizable(name) { out.append(childRel) } else { skipped += 1 }
                }
            }
        }
        return (out, skipped)
    }

    private func isDateFolder(_ name: String) -> Bool {
        name == OrganizePlanner.unknownDate || name.range(of: #"^\d{4}(-\d{2})?"#, options: .regularExpression) != nil
    }

    func scan() { scan(only: nil, thenOrganize: false) }

    /// Reads every candidate (date, place, faces), looks up place names, then builds the plan.
    /// `only`: organize just these files (used right after an import).
    private func scan(only: [String]?, thenOrganize: Bool) {
        guard let root, !isBusy else { return }
        generation += 1
        let gen = generation
        cancelled = false
        phase = .reading(done: 0, total: 0)
        let faces = options.splitByType
        DispatchQueue.global(qos: .userInitiated).async {
            let (files, skipped) = only.map { ($0.filter(isOrganizable), 0) } ?? self.candidateFiles(root: root)
            let cache = MediaInfoCache(root: root)
            var results = [MediaInfo?](repeating: nil, count: files.count)
            let lock = NSLock()
            var done = 0, last = Date.distantPast
            DispatchQueue.main.async { self.phase = .reading(done: 0, total: files.count) }
            DispatchQueue.concurrentPerform(iterations: files.count) { i in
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
                guard gen == self.generation, !self.cancelled else { self.phase = .idle; return }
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

    /// Date folders already in the target, keyed by their date path ("2026/2026-05").
    private func existingFolders(root: URL) -> [String: String] {
        let fm = FileManager.default
        let target = root.appendingPathComponent(options.targetFolder, isDirectory: true)
        func list(_ u: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).filter { !$0.hasPrefix(".") } }
        var out = [String: String]()
        switch options.layout {
        case .flat: break
        case .month:
            for n in list(target) where n.count >= 7 { out[String(n.prefix(7))] = out[String(n.prefix(7))] ?? n }
        case .yearMonth, .yearDay:
            let len = options.layout == .yearMonth ? 7 : 10
            for y in list(target) where y.count == 4 && Int(y) != nil {
                for n in list(target.appendingPathComponent(y)) where n.count >= len && n.hasPrefix(y) {
                    let k = "\(y)/\(n.prefix(len))"
                    out[k] = out[k] ?? "\(y)/\(n)"
                }
            }
        }
        return out
    }

    func replan() {
        guard let root else { return }
        let places = PlaceNamer(root: root).names
        let fm = FileManager.default
        let homeKey = "organizeHome:" + root.path
        if let h = OrganizePlanner.homePlace(infos, places: places) { UserDefaults.standard.set(h, forKey: homeKey) }
        moves = OrganizePlanner.plan(infos, places: places, options: options, existingFolders: existingFolders(root: root),
                                     knownHome: UserDefaults.standard.string(forKey: homeKey),
                                     exists: { fm.fileExists(atPath: root.appendingPathComponent($0).path) })
        inPlace = infos.count - moves.count
        buildPreview()
        phase = .ready
    }

    private func buildPreview() {
        let prefix = options.targetFolder + "/"
        var byFolder = [String: PreviewFolder]()
        for m in moves {
            var rel = String(m.to.dropFirst(prefix.count))
            rel = (rel as NSString).deletingLastPathComponent
            var cat = OrganizeCategory.photos
            if options.splitByType, let c = OrganizeCategory(rawValue: (rel as NSString).lastPathComponent) {
                cat = c; rel = (rel as NSString).deletingLastPathComponent
            }
            let parts = rel.split(separator: "/").map(String.init)
            var f = byFolder[rel] ?? PreviewFolder(id: rel, year: parts.first ?? "", title: parts.last ?? options.targetFolder)
            f.counts[cat, default: 0] += 1
            if f.samples.count < 6, !sidecarExts.contains((m.from as NSString).pathExtension.uppercased()) { f.samples.append(m.from) }
            byFolder[rel] = f
        }
        preview = byFolder.values.sorted { $0.id.localizedStandardCompare($1.id) == .orderedDescending }
    }

    // MARK: Move / undo

    func organize() {
        guard let root, !moves.isEmpty, !isBusy else { return }
        let plan = moves
        cancelled = false
        phase = .moving(done: 0, total: plan.count)
        DispatchQueue.global(qos: .userInitiated).async {
            var last = Date.distantPast
            let r = Organizer(root: root).run(plan, progress: { n, _ in
                guard Date().timeIntervalSince(last) > 0.15 || n == plan.count else { return }
                last = Date()
                DispatchQueue.main.async { self.phase = .moving(done: n, total: plan.count) }
            }, cancelled: { self.cancelled })
            DispatchQueue.main.async {
                var msg = "Organized \(r.moved.formatted()) file\(r.moved == 1 ? "" : "s") into “\(self.options.targetFolder)”."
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
        phase = .moving(done: 0, total: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let n = Organizer(root: root).undoLast()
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
        scan(only: rels, thenOrganize: true)
    }

    func revealTarget() {
        guard let root else { return }
        let u = root.appendingPathComponent(options.targetFolder)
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
                    .frame(width: 330)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { model.refresh() }
        .onChange(of: app.drivePath) { model.refresh() }
        .confirmationDialog("Organize \(model.totalToMove.formatted()) files?", isPresented: $confirm) {
            Button("Organize") { model.organize() }
        } message: {
            Text("They move into “\(model.options.targetFolder)” on \(app.driveName). Nothing is overwritten or deleted, and you can undo this.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.title3.weight(.semibold))
                Text(subline).foregroundStyle(.secondary).font(.callout)
            }
            Spacer()
            if model.canUndo && !model.isBusy {
                Button { model.undo() } label: { Label("Undo Last Organize", systemImage: "arrow.uturn.backward") }
            }
            switch model.phase {
            case .reading, .naming, .moving:
                Button("Stop", role: .cancel) { model.stop() }
            case .ready where model.totalToMove > 0:
                Button("Preview Again") { model.scan() }
                Button { confirm = true } label: { Label("Organize \(model.totalToMove.formatted()) Files", systemImage: "wand.and.stars") }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            default:
                Button { model.scan() } label: { Label("Preview Changes", systemImage: "eye") }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(app.driveURL == nil || model.selected.isEmpty)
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
        case .idle: return "Pick folders and options on the left, then preview. Nothing moves until you confirm."
        case .reading(let d, let t): return t == 0 ? "Finding files…" : "\(d.formatted()) of \(t.formatted()) files"
        case .naming(let d, let t): return "\(d.formatted()) of \(t.formatted()) areas"
        case .moving(let d, let t): return t == 0 ? "Putting files back…" : "\(d.formatted()) of \(t.formatted()) files"
        case .ready:
            var s = "into \(model.preview.count.formatted()) folders"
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
            }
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
                                   description: Text("Every photo and video in the chosen folders is where it belongs."))
        case .idle:
            ContentUnavailableView {
                Label("Preview before anything moves", systemImage: "rectangle.stack.badge.person.crop")
            } description: {
                Text("Photos and videos are sorted by the date they were taken, into one folder per \(model.options.layout == .yearDay ? "day" : "month"), named after where they were taken. Inside, they're split into Photos, Group photos, Videos and Screenshots.")
            } actions: {
                Button("Preview Changes") { model.scan() }.disabled(app.driveURL == nil || model.selected.isEmpty)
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

    var body: some View {
        Form {
            Section {
                ForEach(model.sources, id: \.self) { s in
                    let locked = !s.isEmpty && app.dupes.protected.contains(s)
                    Toggle(isOn: Binding(get: { model.selected.contains(s) && !locked }, set: { _ in model.toggle(s) })) {
                        HStack {
                            Label(s.isEmpty ? "Loose files at the top level" : s, systemImage: s.isEmpty ? "doc.on.doc" : (s == model.options.targetFolder ? "folder.fill" : "folder"))
                            if locked { Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Protected in Duplicates: never moved") }
                        }
                    }
                    .disabled(locked || model.isBusy)
                }
            } header: {
                Text("What to organize")
            } footer: {
                Text("Only photos and videos move. Movies, documents and other files stay where they are. In “\(model.options.targetFolder)”, only its date folders are re-sorted.")
            }

            Section("Layout") {
                TextField("Folder", text: $model.options.targetFolder)
                Picker("Folders", selection: $model.options.layout) {
                    ForEach(FolderLayout.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Split into Photos, Group photos, Videos, Screenshots", isOn: $model.options.splitByType)
                if model.options.splitByType {
                    Stepper("Group photo: \(model.options.groupMinFaces)+ faces", value: $model.options.groupMinFaces, in: 2...10)
                }
                Text(example).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
            }
            .disabled(model.isBusy)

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
            .disabled(model.isBusy)

            Section("After each import") {
                Toggle("Organize new photos automatically", isOn: $model.autoAfterImport)
            }
        }
        .formStyle(.grouped)
    }

    private var example: String {
        var parts = [app.driveName, model.options.targetFolder]
        switch model.options.layout {
        case .yearMonth: parts += ["2026", "2026-05" + (model.options.placeNames ? " - Grand Teton NP" : "")]
        case .month: parts += ["2026-05" + (model.options.placeNames ? " - Grand Teton NP" : "")]
        case .yearDay: parts += ["2026", "2026-05-14" + (model.options.placeNames ? " - Grand Teton NP" : "")]
        case .flat: break
        }
        if model.options.splitByType { parts.append("Group photos") }
        return parts.joined(separator: "/") + "/IMG_0001.HEIC"
    }
}

struct OrganizePreview: View {
    @ObservedObject var model: OrganizeModel

    var body: some View {
        let years = Dictionary(grouping: model.preview, by: \.year)
        List {
            ForEach(years.keys.sorted(by: >), id: \.self) { y in
                Section {
                    ForEach(years[y] ?? []) { f in PreviewRow(folder: f) }
                } header: {
                    HStack {
                        Text(y.isEmpty ? model.options.targetFolder : y).font(.headline)
                        Spacer()
                        Text("\((years[y] ?? []).reduce(0) { $0 + $1.total }.formatted()) files").foregroundStyle(.secondary).monospacedDigit()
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
