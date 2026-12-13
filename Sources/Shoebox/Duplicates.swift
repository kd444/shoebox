import SwiftUI
import AppKit
import CryptoKit
import QuickLookThumbnailing

// MARK: - Model
//
// Duplicates are copies *on the destination* only: files with the same name and size in more than
// one place on the drive. A photo that is on the iPhone and also on the drive is "imported", never a
// duplicate. The file work (verify, move, undo) lives in DuplicateCleaner (Engine.swift).

struct DupGroup: Identifiable {
    let id: String          // key
    let name: String
    let size: Int64
    let paths: [String]
    var wasted: Int64 { size * Int64(paths.count - 1) }
}

enum VerifyState: Equatable { case identical, differs }

struct DupJob {
    var phase: String
    var done = 0, total: Int
    var result = CleanupResult()
    var finished = false
    var lastMessage = ""
    var paused = false
    var stopping = false
    var bytesTotal: Int64 = 0
    var bytesDone: Int64 = 0
    var currentName = ""
    var started = Date()
    var activeSeconds: TimeInterval = 0      // time spent running, not paused
    var resumedAt = Date()

    var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : Double(done) / Double(max(total, 1)) }
    var rate: Double {
        let t = activeSeconds + (paused ? 0 : Date().timeIntervalSince(resumedAt))
        return Double(bytesDone) / max(t, 1)
    }
    var etaText: String {
        guard rate > 0, bytesTotal > bytesDone, bytesDone > 50_000_000 else { return "estimating…" }
        let s = Double(bytesTotal - bytesDone) / rate
        let f = DateComponentsFormatter(); f.allowedUnits = s > 3600 ? [.hour, .minute] : [.minute, .second]; f.unitsStyle = .abbreviated
        return "\(f.string(from: s) ?? "") left"
    }
}

final class DuplicatesModel: ObservableObject {
    unowned let app: AppModel
    @Published private(set) var groups: [DupGroup] = []
    @Published var unchecked = Set<String>()
    @Published var keeperOverride: [String: String] = [:]
    @Published var keepFolder: String? { didSet { UserDefaults.standard.set(keepFolder, forKey: "keepFolder") } }
    @Published var protected: Set<String> { didSet { UserDefaults.standard.set(Array(protected), forKey: "protectedFolders") } }
    @Published var search = ""
    @Published private(set) var verify: [String: VerifyState] = [:]
    @Published private(set) var job: DupJob?
    private var control: JobControl?
    @Published private(set) var canUndo = false
    var isBusy: Bool { job.map { !$0.finished } ?? false }

    init(app: AppModel) {
        self.app = app
        keepFolder = UserDefaults.standard.string(forKey: "keepFolder")
        protected = Set(UserDefaults.standard.stringArray(forKey: "protectedFolders") ?? [])
    }

    var totals: (sets: Int, extras: Int, bytes: Int64) {
        (groups.count, groups.reduce(0) { $0 + $1.paths.count - 1 }, groups.reduce(0) { $0 + $1.wasted })
    }

    var visible: [DupGroup] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? groups : groups.filter { g in g.name.lowercased().contains(q) || g.paths.contains { $0.lowercased().contains(q) } }
    }

    var checkedGroups: [DupGroup] { visible.filter { !unchecked.contains($0.id) } }

    /// Extra copies the current selection would move (protected folders excluded).
    var movableExtras: Int {
        checkedGroups.reduce(0) { n, g in
            let k = keeper(g)
            return n + g.paths.filter { $0 != k && !protected.contains(topFolder($0)) }.count
        }
    }

    var topFolders: [String] {
        Array(Set(groups.flatMap { $0.paths.map(topFolder) })).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var cleaner: DuplicateCleaner? { app.driveURL.map { DuplicateCleaner(root: $0) } }

    func reset() { groups = []; verify = [:]; keeperOverride = [:]; unchecked = []; job = nil; refreshUndo() }

    func recompute() {
        groups = app.onDrive.compactMap { key, paths -> DupGroup? in
            guard paths.count > 1, let first = paths.first else { return nil }
            let parts = key.split(separator: "|")
            return DupGroup(id: key, name: (first as NSString).lastPathComponent,
                            size: Int64(parts.last ?? "0") ?? 0, paths: paths.sorted())
        }
        .sorted { $0.wasted > $1.wasted }
        refreshUndo()
    }

    func keeper(_ g: DupGroup) -> String {
        chooseKeeper(paths: g.paths, override: keeperOverride[g.id], preferredFolder: keepFolder, protected: protected)
    }

    func toggleProtected(_ f: String) {
        if protected.contains(f) { protected.remove(f) } else { protected.insert(f) }
    }

    func cleanUp(toTrash: Bool) {
        guard let cleaner, job == nil || job!.finished else { return }
        let plans = checkedGroups.map { CleanupPlan(id: $0.id, paths: $0.paths, keeper: keeper($0)) }
        guard !plans.isEmpty else { return }
        let prot = protected
        let sizes = Dictionary(uniqueKeysWithValues: checkedGroups.map { ($0.id, $0.size) })
        let control = JobControl()
        self.control = control
        job = DupJob(phase: toTrash ? "Checking and moving to the Trash" : "Checking and moving aside", total: plans.count,
                     bytesTotal: DuplicateCleaner.bytesToCheck(plans, sizes: sizes, protected: prot))
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Cleaning up duplicates")
        DispatchQueue.global(qos: .userInitiated).async {
            var last = Date.distantPast
            var pendingBytes: Int64 = 0, pendingName = ""
            let r = cleaner.run(plans, toTrash: toTrash, protected: prot, control: control, checking: { name, n in
                pendingBytes += Int64(n); pendingName = name
                guard Date().timeIntervalSince(last) > 0.25 else { return }
                last = Date()
                let b = pendingBytes, nm = pendingName; pendingBytes = 0
                DispatchQueue.main.async { self.job?.bytesDone += b; self.job?.currentName = nm }
            }) { done, partial in
                DispatchQueue.main.async { self.job?.done = done; self.job?.result = partial }
            }
            DispatchQueue.main.async {
                ProcessInfo.processInfo.endActivity(activity)
                self.control = nil
                for id in r.identicalSets { self.verify[id] = .identical }
                for id in r.differingSets { self.verify[id] = .differs }
                self.job?.done = r.setsDone; self.job?.result = r; self.job?.finished = true
                self.job?.paused = false; self.job?.stopping = false
                var msg = (r.stopped ? "Stopped after \(r.setsDone.formatted()) of \(plans.count.formatted()) sets. " : "")
                    + "Moved \(r.moved) extra cop\(r.moved == 1 ? "y" : "ies")" + (toTrash ? " to the Trash" : " to “\(duplicatesFolderName)”")
                if r.differentContents > 0 { msg += ". Kept \(r.differentContents) that share a name and size but have different contents" }
                if r.protectedSkipped > 0 { msg += ". Left \(r.protectedSkipped) in protected folders" }
                if r.errors > 0 { msg += ". \(r.errors) couldn't be moved" }
                self.job?.lastMessage = msg + "."
                self.app.rescan()
            }
        }
    }

    func pause() {
        guard let control, job?.paused == false else { return }
        control.pause()
        if let j = job { job?.activeSeconds += Date().timeIntervalSince(j.resumedAt) }
        job?.paused = true
    }

    func resume() {
        guard let control, job?.paused == true else { return }
        control.resume()
        job?.paused = false; job?.resumedAt = Date()
    }

    /// Finishes the file in hand, then stops. Everything already moved stays moved and can be undone.
    func stop() {
        guard let control else { return }
        job?.paused = false; job?.stopping = true
        control.cancel()
    }

    func refreshUndo() { canUndo = cleaner?.canUndo ?? false }

    func undoLast() {
        guard let cleaner else { return }
        let n = cleaner.undoLast()
        job = DupJob(phase: "Undo", total: 0, finished: true, lastMessage: "Put back \(n) file\(n == 1 ? "" : "s") where \(n == 1 ? "it was" : "they were").")
        app.rescan()
    }
}

// MARK: - File thumbnails (drive files)

final class FileThumbs {
    static let shared = FileThumbs()
    private let cache: NSCache<NSURL, NSImage> = { let c = NSCache<NSURL, NSImage>(); c.countLimit = 1000; c.totalCostLimit = 150_000_000; return c }()
    func purge() { cache.removeAllObjects() }
    func load(_ url: URL, size: CGFloat) async -> NSImage? {
        if let i = cache.object(forKey: url as NSURL) { return i }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size),
                                               scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
        guard let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) else { return nil }
        let img = rep.nsImage
        cache.setObject(img, forKey: url as NSURL, cost: imageCost(img))
        return img
    }
}

// MARK: - View

struct DuplicatesView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var model: DuplicatesModel
    @State private var confirmTrash = false
    @State private var confirmMove = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.groups.isEmpty {
                ContentUnavailableView(app.indexState == .noDrive ? "No destination" : "No duplicates",
                                       systemImage: "checkmark.seal",
                                       description: Text(scanning ? "Still checking the drive…" : "No photo or video appears more than once on \(app.driveName)."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.visible) { g in DupRow(group: g, model: model) }
                    }
                    .padding(12)
                }
                .background(Color(nsColor: .controlBackgroundColor))
            }
        }
        .searchable(text: $model.search, placement: .toolbar, prompt: "Name or folder")
        .confirmationDialog("Move \(extrasChecked) extra copies to the Trash?", isPresented: $confirmTrash) {
            Button("Move to Trash", role: .destructive) { model.cleanUp(toTrash: true) }
        } message: {
            Text("Each copy is checked byte-for-byte first. One copy of every photo is kept. You can undo this, or restore from the Trash.")
        }
        .confirmationDialog("Move \(extrasChecked) extra copies aside?", isPresented: $confirmMove) {
            Button("Move to “\(duplicatesFolderName)”") { model.cleanUp(toTrash: false) }
        } message: {
            Text("They go into a “\(duplicatesFolderName)” folder on \(app.driveName), keeping their original folder structure, so you can review them and delete the folder when you're happy. Each copy is checked byte-for-byte first.")
        }
    }

    private var scanning: Bool { if case .scanning = app.indexState { return true } else { return false } }
    private var extrasChecked: Int { model.movableExtras }

    private var header: some View {
        let t = model.totals
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(t.extras.formatted()) extra copies").font(.title3.weight(.semibold))
                Text("in \(t.sets.formatted()) sets · \(human(t.bytes)) could be freed").foregroundStyle(.secondary)
                Spacer()
                if model.canUndo {
                    Button { model.undoLast() } label: { Label("Undo Last Cleanup", systemImage: "arrow.uturn.backward") }
                }
            }
            HStack(spacing: 12) {
                Menu {
                    ForEach(model.topFolders, id: \.self) { f in
                        Button { model.toggleProtected(f) } label: {
                            if model.protected.contains(f) { Label(f.isEmpty ? "Top level" : f, systemImage: "checkmark") }
                            else { Text(f.isEmpty ? "Top level" : f) }
                        }
                    }
                } label: {
                    Label(model.protected.isEmpty ? "Protect Folders" : "Protected: \(model.protected.count)", systemImage: "lock.shield")
                }
                .fixedSize()
                .help("Files in protected folders are never moved, even if they're duplicates.")
                Picker("Keep the copy in", selection: $model.keepFolder) {
                    Text("Best guess (organized folders, not Downloads)").tag(String?.none)
                    Divider()
                    ForEach(model.topFolders, id: \.self) { f in Text(f.isEmpty ? "Top level of drive" : f).tag(String?.some(f)) }
                }
                .frame(maxWidth: 420)
                Spacer()
                Button(model.unchecked.isEmpty ? "Deselect All" : "Select All") {
                    model.unchecked = model.unchecked.isEmpty ? Set(model.visible.map(\.id)) : []
                }
                Button("Move Extras Aside…") { confirmMove = true }
                    .disabled(extrasChecked == 0 || busy)
                Button("Move Extras to Trash…") { confirmTrash = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(extrasChecked == 0 || busy)
            }
            if let j = model.job {
                if j.finished {
                    Label(j.lastMessage, systemImage: j.result.errors > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(j.result.errors > 0 ? .orange : .green)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(j.stopping ? "Stopping…" : j.paused ? "Paused" : "\(j.phase)…").fontWeight(.semibold)
                            Text("\(j.done.formatted()) of \(j.total.formatted()) sets").monospacedDigit()
                            if !j.paused && !j.stopping { Text(j.currentName).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                            Spacer()
                            if j.paused {
                                Button { model.resume() } label: { Label("Resume", systemImage: "play.fill") }
                            } else {
                                Button { model.pause() } label: { Label("Pause", systemImage: "pause.fill") }.disabled(j.stopping)
                            }
                            Button(role: .cancel) { model.stop() } label: { Label("Stop", systemImage: "stop.fill") }.disabled(j.stopping)
                        }
                        ProgressView(value: j.fraction).tint(j.paused ? .orange : .accentColor)
                        HStack {
                            Text("Checked \(human(j.bytesDone)) of \(human(j.bytesTotal))" + (j.paused ? "" : " · \(human(Int64(j.rate)))/s · \(j.etaText)"))
                            Text("· \(j.result.moved.formatted()) moved so far").foregroundStyle(.secondary)
                        }
                        .font(.caption).monospacedDigit()
                        Text(j.paused ? "Nothing is happening while paused. You can quit safely; everything moved so far can be undone."
                                      : "Pause or Stop at any time: files already moved stay moved and can be undone.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Duplicates are extra copies *on \(app.driveName)*: the same file in more than one folder there. A photo on your iPhone and on the drive is “imported”, not a duplicate. Contents are compared byte-for-byte before anything moves, protected folders are never touched, and nothing is deleted permanently.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.bar)
    }

    private var busy: Bool { model.job.map { !$0.finished } ?? false }
}

struct DupRow: View {
    @EnvironmentObject var app: AppModel
    let group: DupGroup
    @ObservedObject var model: DuplicatesModel
    @State private var thumb: NSImage?

    var body: some View {
        let keep = model.keeper(group)
        HStack(alignment: .top, spacing: 12) {
            Toggle("", isOn: Binding(get: { !model.unchecked.contains(group.id) },
                                     set: { on in if on { model.unchecked.remove(group.id) } else { model.unchecked.insert(group.id) } }))
                .toggleStyle(.checkbox).labelsHidden()
            Color(nsColor: .quaternaryLabelColor)
                .frame(width: 72, height: 72)
                .overlay { if let thumb { Image(nsImage: thumb).resizable().scaledToFill() } }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .onTapGesture(count: 2) { if let u = app.url(forRel: keep) { NSWorkspace.shared.open(u) } }
                .task(id: keep) { if let u = app.url(forRel: keep) { thumb = await FileThumbs.shared.load(u, size: 144) } }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(group.name).fontWeight(.semibold)
                    Text("\(group.paths.count) copies · \(human(group.size)) each").foregroundStyle(.secondary)
                    switch model.verify[group.id] {
                    case .identical?: Label("Identical", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.caption)
                    case .differs?: Label("Contents differ, not moved", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                    case nil: EmptyView()
                    }
                }
                ForEach(group.paths, id: \.self) { p in
                    HStack(spacing: 8) {
                        Button { model.keeperOverride[group.id] = p } label: {
                            Image(systemName: p == keep ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(p == keep ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain).help("Keep this copy")
                        Text(p).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(p == keep ? .primary : .secondary)
                        if p == keep { Text("KEEP").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.accentColor) }
                        if model.protected.contains(topFolder(p)) { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).help("Protected folder: never moved") }
                        Spacer()
                        Button { app.reveal([p]) } label: { Image(systemName: "magnifyingglass.circle") }
                            .buttonStyle(.borderless).help("Show in Finder")
                    }
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}
