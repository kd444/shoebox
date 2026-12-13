import SwiftUI
import AppKit
import AVKit
import QuickLook

/// Asks before quitting in the middle of an import or cleanup. Quitting anyway is still safe: files
/// already copied are kept, the partial one is discarded on next launch, and cleanups stay undoable.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let m = AppModel.shared, m.isImporting || m.dupes.isBusy || m.organize.isBusy else { return .terminateNow }
        let a = NSAlert()
        a.messageText = m.isImporting ? "An import is still running" : m.organize.isBusy ? "Organizing is still running" : "A duplicate cleanup is still running"
        a.informativeText = m.isImporting
            ? "If you quit now, everything copied so far is kept and the rest stays on your iPhone. Next time, click Import to pick up where you left off."
            : "If you quit now, files already moved stay moved and Undo can still put them back."
        a.addButton(withTitle: "Keep Running")
        a.addButton(withTitle: "Quit Anyway")
        guard a.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        if m.isImporting { m.stop() }
        m.organize.stop()
        return .terminateNow
    }
}

@main
struct ShoeboxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup("Shoebox") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 640)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .pasteboard) {
                Button("Select All Shown") { model.selectAllVisible() }.keyboardShortcut("a")
            }
            CommandGroup(after: .toolbar) {
                Button("Quick Look") { model.preview() }.keyboardShortcut("y").disabled(model.focused == nil)
                Button("as Grid") { model.viewStyle = .grid }.keyboardShortcut("1")
                Button("as List") { model.viewStyle = .list }.keyboardShortcut("2")
                Divider()
            }
            CommandMenu("Import") {
                Button("Import All New") { model.importAllNew() }.keyboardShortcut("i")
                    .disabled(model.counts.new == 0)
                Button("Import Selected") { model.importSelected() }.keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(model.selectedNew.isEmpty)
                Button("Stop Import") { model.stop() }.keyboardShortcut(".").disabled(!model.isImporting)
                Divider()
                Button("Rescan Destination") { model.rescan() }.keyboardShortcut("r")
                Button("Add Import Location…") { model.addLocation() }
                Divider()
                Button("Find Duplicates on Destination") { model.mode = .duplicates }.keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Organize Destination…") { model.mode = .organize }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }
        Settings { SettingsView().environmentObject(model) }
    }
}

// MARK: - Root

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showInspector = true

    var body: some View {
        NavigationSplitView {
            Sidebar(dupes: model.dupes)
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            switch model.mode {
            case .phone: phoneDetail
            case .duplicates:
                DuplicatesView(model: model.dupes)
                    .navigationTitle("Duplicates")
                    .navigationSubtitle(model.driveName)
            case .organize:
                OrganizeView(model: model.organize)
                    .navigationTitle("Organize")
                    .navigationSubtitle(model.driveName)
            }
        }
        .quickLookPreview($model.previewURL)
        .alert("Shoebox", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        } message: { Text(model.alert ?? "") }
    }

    private var phoneDetail: some View {
        VStack(spacing: 0) {
            SummaryBar()
            Divider()
            if model.phone.state != .ready {
                PhoneEmptyState()
            } else if model.sections.isEmpty {
                ContentUnavailableView(model.filter == .new && model.folderFilter == nil ? "Everything is imported" : "Nothing to show",
                                       systemImage: model.filter == .new ? "checkmark.seal" : "photo.on.rectangle",
                                       description: Text(model.filter == .new && model.folderFilter == nil
                                                         ? "Every photo and video on this iPhone is already on \(model.driveName)."
                                                         : "Try a different filter, folder or search."))
            } else if model.viewStyle == .grid {
                PhotoGrid()
            } else {
                PhotoList()
            }
        }
        .overlay(alignment: .bottom) {
            if let name = model.previewLoading {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading \(name) from iPhone…") }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule()).padding(16)
            }
        }
        .navigationTitle(model.phone.deviceName ?? "Shoebox")
        .navigationSubtitle(subtitle)
        .searchable(text: $model.search, placement: .toolbar, prompt: "File name")
        .toolbar { phoneToolbar }
        .inspector(isPresented: $showInspector) {
            Inspector().inspectorColumnWidth(min: 260, ideal: 300, max: 380)
        }
    }

    private var subtitle: String {
        guard model.counts.total > 0 else { return "" }
        var s = "\(model.counts.total.formatted()) items · \(model.counts.new.formatted()) not imported"
        if let f = model.folderFilter { s += " · in \(f.isEmpty ? "top level" : f)" }
        return s
    }

    @ToolbarContentBuilder private var phoneToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Show", selection: $model.filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 300)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("View", selection: $model.viewStyle) {
                Image(systemName: "square.grid.2x2").tag(ViewStyle.grid).help("Grid (⌘1)")
                Image(systemName: "list.bullet").tag(ViewStyle.list).help("List (⌘2)")
            }
            .pickerStyle(.segmented)
            if model.viewStyle == .grid {
                Slider(value: $model.tileSize, in: 80...260) { Text("Size") }.frame(width: 80).help("Thumbnail size")
            }
            Button { model.preview() } label: { Label("Quick Look", systemImage: "eye") }
                .help("Quick Look (Space or ⌘Y)").disabled(model.focused == nil)
            if !model.selectedNew.isEmpty {
                Button { model.importSelected() } label: { Label("Import \(model.selectedNew.count) Selected", systemImage: "square.and.arrow.down") }
                    .help("Import the selected items that aren't on the drive yet")
            }
            if model.counts.new == 0 && model.counts.total > 0 {
                Label("Up to Date", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon).foregroundStyle(.green)
            } else {
                Button { model.importAllNew() } label: {
                    Label("Import \(model.counts.new.formatted()) New", systemImage: "square.and.arrow.down.on.square").labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.counts.new == 0 || model.driveURL == nil || model.phone.state != .ready || model.isImporting)
            }
            Button { showInspector.toggle() } label: { Label("Info", systemImage: "sidebar.right") }
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var dupes: DuplicatesModel
    @State private var dropTarget: String?

    var body: some View {
        List {
            Section("iPhone") {
                row(selected: model.mode == .phone && model.filter == .all && model.folderFilter == nil, action: { show(.all) }) {
                    HStack(spacing: 10) {
                        Image(systemName: "iphone").font(.title2)
                            .foregroundStyle(model.phone.state == .ready ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.phone.deviceName ?? "No iPhone").fontWeight(.medium)
                            Text(model.phone.state.label).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if case .reading = model.phone.state { ProgressView().controlSize(.small) }
                    }
                    .padding(.vertical, 3)
                }
                .contextMenu { Button("Reconnect") { model.phone.reconnect() } }
                ForEach([Filter.new, .imported]) { f in
                    row(selected: model.mode == .phone && model.filter == f && model.folderFilter == nil, action: { show(f) }) {
                        HStack {
                            Label(f.rawValue, systemImage: f.icon)
                            Spacer()
                            Text((f == .new ? model.counts.new : model.counts.imported).formatted())
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }

            Section {
                ForEach(model.folders) { f in
                    row(selected: model.mode == .phone && model.folderFilter == f.name, action: {
                        model.mode = .phone; model.filter = .imported; model.folderFilter = f.name
                    }) {
                        HStack {
                            Label(f.title, systemImage: dropTarget == f.name ? "folder.fill.badge.plus" : (f.name == model.destFolder ? "folder.fill" : "folder"))
                            Spacer()
                            if f.phoneItems > 0 { Text(f.phoneItems.formatted()).foregroundStyle(.secondary).monospacedDigit() }
                        }
                    }
                    .background(dropTarget == f.name ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .onDrop(of: [.text], isTargeted: Binding(get: { dropTarget == f.name }, set: { dropTarget = $0 ? f.name : nil })) {
                        model.handleDrop($0, into: f.name)
                    }
                    .contextMenu {
                        Button("Open in Finder") { model.revealFolder(f.name) }
                        Button("Import Selected Here") {
                            model.enqueue(model.selectedNew, into: f.name)
                        }.disabled(model.selectedNew.isEmpty)
                    }
                    .help(f.phoneItems > 0 ? "\(f.phoneItems) of this iPhone's items are in \(f.title). Click to show them; drop photos here to import into it."
                                           : "Drop photos here to import them into \(f.title).")
                }
            } header: {
                Text("On \(model.driveName)")
            }

            Section("Clean Up") {
                row(selected: model.mode == .duplicates, action: { model.mode = .duplicates }) {
                    HStack {
                        Label("Duplicates", systemImage: "square.on.square")
                        Spacer()
                        if !dupes.groups.isEmpty { Text(dupes.totals.extras.formatted()).foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                row(selected: model.mode == .organize, action: { model.mode = .organize }) {
                    Label("Organize", systemImage: "wand.and.stars")
                }
            }

            Section("Import To") {
                ForEach(model.destinations) { d in
                    Button { model.drivePath = d.url.path } label: {
                        HStack {
                            Label(d.name, systemImage: d.icon)
                            Spacer()
                            if d.url.path == model.drivePath { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(d.url.path)
                    .contextMenu {
                        Button("Show in Finder") { NSWorkspace.shared.open(d.url) }
                        if d.kind == .folder { Button("Remove from List") { model.removeLocation(d) } }
                    }
                }
                Button { model.addLocation() } label: { Label("Add Location…", systemImage: "plus") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                if model.driveURL != nil {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(human(model.freeSpace)) free").font(.caption)
                        indexStatus.font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func show(_ f: Filter) { model.mode = .phone; model.folderFilter = nil; model.filter = f }

    private func row<C: View>(selected: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> C) -> some View {
        Button(action: action) { content().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .padding(.vertical, 2)
            .listRowBackground(selected ? Color.accentColor.opacity(0.18).clipShape(RoundedRectangle(cornerRadius: 6)) : nil)
    }

    @ViewBuilder private var indexStatus: some View {
        switch model.indexState {
        case .noDrive: Text("Not connected")
        case .scanning(let d, let f):
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Checking… \(d.formatted()) folders, \(f.formatted()) photos")
            }
        case .ready(let f):
            HStack {
                Text("\(f.formatted()) photos & videos here")
                Spacer()
                Button { model.rescan() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("Rescan (⌘R)")
            }
        }
    }
}

// MARK: - Summary / progress

struct SummaryBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let c = model.counts
        VStack(alignment: .leading, spacing: 8) {
            if let j = model.job, !j.finished {
                HStack {
                    Image(systemName: j.paused ? "pause.circle.fill" : "arrow.down.circle.fill")
                        .foregroundStyle(j.paused ? Color.orange : Color.accentColor)
                    Text(j.paused ? (j.currentName.isEmpty ? "Paused" : "Pausing after this file…")
                                  : "Importing \(min(j.done + j.failed + j.skipped + 1, j.total).formatted()) of \(j.total.formatted())")
                        .fontWeight(.semibold)
                    Text(j.currentName).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text("\(human(j.bytesDone)) of \(human(j.bytesTotal))" + (j.paused ? "" : " · \(human(Int64(j.rate)))/s · \(j.etaText)"))
                        .foregroundStyle(.secondary).monospacedDigit()
                    if j.paused {
                        Button { model.resumeImport() } label: { Label("Resume", systemImage: "play.fill") }
                    } else {
                        Button { model.pauseImport() } label: { Label("Pause", systemImage: "pause.fill") }
                    }
                    Button("Stop", role: .cancel) { model.stop() }
                }
                ProgressView(value: j.fraction).progressViewStyle(.linear).tint(j.paused ? .orange : .accentColor)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    if c.total == 0 {
                        Text(model.phone.state == .ready ? "No photos on this iPhone" : "Waiting for iPhone").foregroundStyle(.secondary)
                    } else if c.new == 0 {
                        Label("All \(c.total.formatted()) items are on \(model.driveName)", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green).fontWeight(.semibold)
                    } else {
                        Text("\(c.imported.formatted()) imported").fontWeight(.semibold)
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(c.new.formatted()) left (\(human(c.newBytes)))").foregroundStyle(Color.accentColor).fontWeight(.semibold)
                    }
                    Spacer()
                    if let j = model.job, j.finished {
                        Text("Last import: \(j.done.formatted()) copied" + (j.failed > 0 ? ", \(j.failed) failed" : ""))
                            .foregroundStyle(j.failed > 0 ? .orange : .secondary).font(.callout)
                    }
                }
                if c.total > 0 {
                    ProgressView(value: Double(c.imported), total: Double(max(c.total, 1))).tint(c.new == 0 ? .green : .accentColor)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }
}

struct PhoneEmptyState: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: model.phone.state == .locked ? "lock.iphone" : "iphone.gen3.radiowaves.left.and.right")
                .font(.system(size: 54, weight: .light)).foregroundStyle(.secondary)
            Text(model.phone.state.label).font(.title3)
            if case .reading(let p) = model.phone.state {
                ProgressView(value: Double(p), total: 100).frame(width: 260)
                Text("Large libraries can take a minute.").foregroundStyle(.secondary)
            } else if model.phone.state == .searching {
                Text("Unlock it and tap **Trust** if asked.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Grid

struct PhotoGrid: View {
    @EnvironmentObject var model: AppModel
    @FocusState private var focused: Bool
    @State private var columns = 4

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView { GridContent(onTap: { focused = true }) }
                    .onChange(of: model.focused) { _, id in if let id { proxy.scrollTo(id) } }
            }
            .onAppear { columns = cols(geo.size.width, model.tileSize) }
            .onChange(of: geo.size.width) { _, w in columns = cols(w, model.tileSize) }
            .onChange(of: model.tileSize) { _, t in columns = cols(geo.size.width, t) }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) { model.preview(); return .handled }
        .onKeyPress(.leftArrow) { model.moveFocus(by: -1); return .handled }
        .onKeyPress(.rightArrow) { model.moveFocus(by: 1); return .handled }
        .onKeyPress(.upArrow) { model.moveFocus(by: -columns); return .handled }
        .onKeyPress(.downArrow) { model.moveFocus(by: columns); return .handled }
        .onKeyPress(.return) { if let f = model.focused { model.openInDefaultApp(f) }; return .handled }
    }

    private func cols(_ width: CGFloat, _ tile: Double) -> Int { max(1, Int((width - 24) / CGFloat(tile + 4))) }
}

struct GridContent: View {
    @EnvironmentObject var model: AppModel
    let onTap: () -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: model.tileSize, maximum: model.tileSize * 1.4), spacing: 4)],
                  spacing: 4, pinnedViews: [.sectionHeaders]) {
            ForEach(model.sections) { s in
                Section {
                    ForEach(s.items) { it in GridCell(item: it, onTap: onTap) }
                } header: {
                    MonthHeader(section: s)
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
    }
}

struct GridCell: View {
    @EnvironmentObject var model: AppModel
    let item: PhoneItem
    let onTap: () -> Void

    var body: some View {
        Tile(item: item, status: model.status(item), selected: model.selection.contains(item.id))
            .id(item.id)
            .onTapGesture(count: 2) { model.click(item.id, command: false, shift: false); model.preview(item.id) }
            .simultaneousGesture(TapGesture().onEnded {
                let f = NSEvent.modifierFlags
                model.click(item.id, command: f.contains(.command), shift: f.contains(.shift))
                onTap()
            })
            .onDrag { model.dragProvider(for: item) }
            .contextMenu { ItemMenu(item: item) }
    }
}

struct MonthHeader: View {
    @EnvironmentObject var model: AppModel
    let section: MonthSection
    var body: some View {
        HStack {
            Text(section.title).font(.headline)
            Text("\(section.items.count)").foregroundStyle(.secondary)
            Spacer()
            if section.newCount > 0 {
                Text("\(section.newCount) not imported").font(.callout).foregroundStyle(Color.accentColor)
                Button("Import") { model.importMonth(section) }.controlSize(.small)
            } else {
                Label("Imported", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 4)
        .background(.bar)
    }
}

struct Tile: View {
    let item: PhoneItem
    let status: ItemStatus
    let selected: Bool
    @State private var image: NSImage?

    var body: some View {
        Color(nsColor: .quaternaryLabelColor)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: item.isVideo ? "video" : "photo").foregroundStyle(.tertiary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .opacity(status.isImported ? 0.78 : 1)
            .overlay(alignment: .topLeading) {
                if item.isVideo {
                    Image(systemName: "play.fill").font(.caption2).padding(5)
                        .foregroundStyle(.white).shadow(radius: 2)
                }
            }
            .overlay(alignment: .bottomTrailing) { StatusBadge(status: status).padding(5) }
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: selected ? 3 : 0)
            }
            .contentShape(Rectangle())
            .help("\(item.name) · \(human(item.size)) · \(status.label)")
            .task(id: item.key) { image = await Thumbnails.shared.load(item.file, key: item.key) }
    }
}

struct StatusBadge: View {
    let status: ItemStatus
    var body: some View {
        switch status {
        case .onDrive:
            Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .green)
        case .importedEarlier:
            Image(systemName: "clock.arrow.circlepath").symbolRenderingMode(.palette).foregroundStyle(.white).padding(2)
                .background(.gray, in: Circle())
        case .new:
            Text("NEW").font(.system(size: 9, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.accentColor, in: Capsule()).foregroundStyle(.white)
        case .queued:
            Image(systemName: "clock.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .orange)
        case .importing:
            ProgressView().controlSize(.small).padding(3).background(.regularMaterial, in: Circle())
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .red)
        }
    }
}

struct ItemMenu: View {
    @EnvironmentObject var model: AppModel
    let item: PhoneItem
    var body: some View {
        let st = model.status(item)
        Button("Quick Look") { model.preview(item.id) }
        Button("Open") { model.openInDefaultApp(item.id) }
        Divider()
        if !st.isImported { Button("Import") { model.enqueue([item], into: nil) } }
        if model.selection.count > 1 && model.selection.contains(item.id) && !model.selectedNew.isEmpty {
            Button("Import \(model.selectedNew.count) Selected") { model.importSelected() }
        }
        if case .onDrive(let paths) = st {
            Button("Show in Finder") { model.reveal(paths) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.url(forRel: paths[0])?.path ?? "", forType: .string)
            }
        }
    }
}

// MARK: - List

struct PhotoList: View {
    @EnvironmentObject var model: AppModel
    @State private var sort = [KeyPathComparator(\PhoneItem.date, order: .reverse)]

    var body: some View {
        Table(model.flat.sorted(using: sort), selection: $model.selection, sortOrder: $sort) {
            TableColumn("") { it in ListThumb(item: it) }.width(34)
            TableColumn("Name", value: \.name) { it in
                HStack(spacing: 4) {
                    if it.isVideo { Image(systemName: "play.rectangle").foregroundStyle(.secondary) }
                    Text(it.name)
                }
            }.width(min: 140, ideal: 180)
            TableColumn("Taken", value: \.date) { it in
                Text(it.date == .distantPast ? "—" : it.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }.width(min: 120, ideal: 150)
            TableColumn("Size", value: \.size) { it in Text(human(it.size)).foregroundStyle(.secondary).monospacedDigit() }
                .width(min: 60, ideal: 70)
            TableColumn("Status") { it in
                let s = model.status(it)
                HStack(spacing: 4) { StatusBadge(status: s).scaleEffect(0.85); Text(s.label) }
            }.width(min: 110, ideal: 120)
            TableColumn("Where on \(model.driveName)") { it in
                if case .onDrive(let paths) = model.status(it) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        Text(folderOf(paths[0])).lineLimit(1).truncationMode(.middle).help(paths.joined(separator: "\n"))
                        if paths.count > 1 { Text("+\(paths.count - 1)").font(.caption).padding(.horizontal, 4)
                            .background(.quaternary, in: Capsule()).help(paths.joined(separator: "\n")) }
                    }
                } else if case .importedEarlier(let p) = model.status(it) {
                    Text("was in \(folderOf(p))").foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
        }
        .contextMenu(forSelectionType: Int.self) { ids in
            if let id = ids.first, let it = model.item(id) { ItemMenu(item: it) }
        } primaryAction: { ids in
            if let id = ids.first { model.preview(id) }
        }
        .onKeyPress(.space) { model.preview(); return .handled }
        .onDrag {
            if let f = model.focused, let it = model.item(f) { return model.dragProvider(for: it) }
            return NSItemProvider()
        }
    }
}

func folderOf(_ rel: String) -> String {
    let d = (rel as NSString).deletingLastPathComponent
    return d.isEmpty ? "Top level" : d
}

struct ListThumb: View {
    let item: PhoneItem
    @State private var image: NSImage?
    var body: some View {
        Color(nsColor: .quaternaryLabelColor)
            .frame(width: 26, height: 26)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .task(id: item.key) { image = await Thumbnails.shared.load(item.file, key: item.key) }
    }
}

// MARK: - Inspector

struct Inspector: View {
    @EnvironmentObject var model: AppModel
    @State private var image: NSImage?
    @State private var player: AVPlayer?

    var body: some View {
        if model.selection.count > 1 {
            multi
        } else if let id = model.focused, let it = model.item(id) {
            single(it)
        } else {
            ContentUnavailableView("No Selection", systemImage: "photo",
                                   description: Text("Click a photo to see where it is. Press Space to preview it. Drag photos onto a folder in the sidebar, or out to Finder."))
        }
    }

    private var multi: some View {
        let sel = model.selection.compactMap { model.item($0) }
        let new = sel.filter { !model.status($0).isImported }
        return VStack(alignment: .leading, spacing: 12) {
            Text("\(sel.count) items selected").font(.title3.weight(.semibold))
            LabeledContent("Not imported", value: "\(new.count) (\(human(new.reduce(0) { $0 + $1.size })))")
            LabeledContent("Already imported", value: "\(sel.count - new.count)")
            if !new.isEmpty {
                Button("Import \(new.count) Items") { model.importSelected() }.buttonStyle(.borderedProminent)
                Text("Or drag them onto a folder in the sidebar.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
    }

    private func single(_ it: PhoneItem) -> some View {
        let st = model.status(it)
        let driveVideo: URL? = {
            if it.isVideo, case .onDrive(let p) = st { return model.url(forRel: p[0]) }
            return nil
        }()
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Group {
                    if driveVideo != nil, let player {
                        PlayerView(player: player).aspectRatio(1, contentMode: .fit)
                    } else {
                        Color(nsColor: .quaternaryLabelColor)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay { if let image { Image(nsImage: image).resizable().scaledToFit() } }
                            .overlay { if it.isVideo { Image(systemName: "play.circle.fill").font(.system(size: 44)).foregroundStyle(.white.opacity(0.9)).shadow(radius: 4) } }
                            .onTapGesture { model.preview(it.id) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .task(id: it.key) {
                    image = await Thumbnails.shared.load(it.file, key: it.key)
                    player = driveVideo.map { AVPlayer(url: $0) }
                }

                HStack {
                    Button { model.preview(it.id) } label: { Label("Quick Look", systemImage: "eye") }
                    Button { model.openInDefaultApp(it.id) } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                }
                .controlSize(.small)

                Text(it.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                Group {
                    LabeledContent("Taken", value: it.date == .distantPast ? "Unknown" : it.date.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Size", value: human(it.size))
                    LabeledContent("Kind", value: it.ext.uppercased() + (it.isVideo ? " video" : " photo"))
                }.font(.callout)

                Divider()
                switch st {
                case .onDrive(let paths):
                    Label(paths.count > 1 ? "On \(model.driveName) in \(paths.count) places" : "On \(model.driveName)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).fontWeight(.medium)
                    ForEach(paths, id: \.self) { p in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                Image(systemName: "folder").foregroundStyle(.secondary)
                                Text((p as NSString).deletingLastPathComponent.isEmpty ? "Top level" : (p as NSString).deletingLastPathComponent)
                                    .fontWeight(.medium)
                            }
                            Text(p).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3)
                            Button("Show in Finder") { model.reveal([p]) }.controlSize(.small)
                        }
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    }
                    if paths.count > 1 {
                        Button("Review Duplicates…") { model.dupes.search = it.name; model.mode = .duplicates }.controlSize(.small)
                    }
                case .importedEarlier(let p):
                    Label("Imported before, but no longer on \(model.driveName)", systemImage: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    Text("Was saved to \(p)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Import Again") { model.enqueue([it], into: nil) }
                case .new:
                    Label("Not imported yet", systemImage: "circle.dashed").foregroundStyle(Color.accentColor).fontWeight(.medium)
                    Button("Import") { model.enqueue([it], into: nil) }.buttonStyle(.borderedProminent)
                    Text("Or drag it onto a folder in the sidebar, or into Finder.").font(.caption).foregroundStyle(.secondary)
                case .queued:
                    Label("Waiting to import", systemImage: "clock").foregroundStyle(.orange)
                case .importing:
                    Label("Importing…", systemImage: "arrow.down.circle").foregroundStyle(Color.accentColor)
                case .failed(let m):
                    Label("Import failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(m).font(.caption).foregroundStyle(.secondary)
                    Button("Try Again") { model.enqueue([it], into: nil) }
                }
            }
            .padding()
        }
    }
}

/// AppKit's player view (SwiftUI's VideoPlayer crashes in apps built outside Xcode).
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView(); v.player = player; v.controlsStyle = .inline; v.videoGravity = .resizeAspect
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Section("New imports") {
                TextField("Folder name", text: $model.destFolder)
                Picker("Organize into", selection: $model.layout) {
                    ForEach(FolderLayout.allCases) { Text($0.label).tag($0) }
                }
                Text("Example: \(model.driveName)/\(example)").font(.caption).foregroundStyle(.secondary)
            }
            Section("Quality") {
                Picker("Photos", selection: $model.photoFormat) {
                    ForEach(PhotoFormat.allCases) { Text($0.label).tag($0) }
                }
                Text(model.photoFormat == .original
                     ? "Files are copied exactly as they are on your iPhone: same bytes, full resolution, all metadata (date, location, camera). Videos are always copied as-is."
                     : "HEIC photos are re-encoded as JPEG at maximum quality with all metadata kept. JPEG files are larger and open everywhere, but it isn't a bit-for-bit copy. Videos and other formats are copied as-is.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("For originals, set your iPhone's Settings → Apps → Photos → Transfer to Mac or PC to **Keep Originals**.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Safety") {
                Label("Never deletes or changes anything on your iPhone", systemImage: "iphone")
                Label("Never overwrites a file: name clashes get a new name", systemImage: "doc.on.doc")
                Label("Checks every copy's size before marking it imported", systemImage: "checkmark.shield")
                Label("Checks free space before importing", systemImage: "internaldrive")
                Label("Duplicate cleanup compares contents byte-for-byte, skips protected folders, and can be undone", systemImage: "arrow.uturn.backward")
                Label("Organize shows a preview first, never overwrites, and can be undone", systemImage: "wand.and.stars")
            }
            .font(.callout)
            Section("When an import finishes") {
                Toggle("Show a notification", isOn: $model.notifyWhenDone)
            }
            Section("How “already imported” works") {
                Text("A photo counts as imported if a file with the same name and size is anywhere on the destination, in any folder, or if this app imported it before (recorded in .iphone-import/ledger.tsv on the destination). Moving or renaming folders is fine.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .padding(.vertical, 8)
    }

    private var example: String {
        guard model.layout != .flat else { return "\(model.destFolder)/IMG_0001.HEIC" }
        let f = DateFormatter(); f.dateFormat = model.layout.rawValue
        return "\(model.destFolder)/\(f.string(from: Date()))/IMG_0001.HEIC"
    }
}
