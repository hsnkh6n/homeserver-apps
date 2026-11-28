import AVKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// One row of a listing (folder, search, trash or recents).
struct FileEntry: Identifiable, Hashable {
    let json: JSON
    var id: String { json["path"].string ?? json["id"].text }
    var name: String { json["name"].text }
    var isDir: Bool { json["dir"].isTrue }
    var size: Double { json["size"].double ?? -1 }
    var kind: String { json["kind"].string ?? (isDir ? "Folder" : "File") }
    var mtime: Double { json["mtime"].double ?? json["deleted_at"].double ?? 0 }
    var icon: String {
        if isDir { return "folder.fill" }
        if json["package"].isTrue { return "shippingbox" }
        let k = kind.lowercased()
        if k.contains("video") || k.contains("movie") { return "film" }
        if k.contains("audio") || k.contains("music") { return "music.note" }
        if k.contains("image") || k.contains("photo") { return "photo" }
        if k.contains("pdf") { return "doc.richtext" }
        if k.contains("archive") || k.contains("zip") { return "doc.zipper" }
        if json["text"].isTrue { return "doc.text" }
        return "doc"
    }
}

/// The Storage tab's Finder: browse, search, upload (chunked, resumable),
/// download, preview, play, rename, move, trash. Same rules as the panel —
/// a user account sees only what the server lets it see.
@MainActor
struct FilesView: View {
    @ViewEnvironment(AppModel.self) private var model

    enum Mode: Hashable { case folder, trash, recents }

    @ViewState private var places: JSON = .null
    @ViewState private var root = "cloud"
    @ViewState private var path = ""
    @ViewState private var mode: Mode = .folder
    @ViewState private var listing: JSON = .null
    @ViewState private var entries: [Entry] = []
    @ViewState private var selection = Set<Entry.ID>()
    @ViewState private var query = ""
    @ViewState private var error: String?
    @ViewState private var loading = false
    @ViewState private var preview: Entry?
    @ViewState private var renaming: Entry?
    @ViewState private var newName = ""
    @ViewState private var uploads = UploadQueue()
    @ViewState private var dropTarget = false
    #if os(iOS)
    @ViewState private var editMode: EditMode = .inactive
    @ViewState private var showPhotos = false
    @ViewState private var photoItems: [PhotosPickerItem] = []
    #endif

    typealias Entry = FileEntry

    var writable: Bool { mode == .folder && listing["writable"].isTrue }
    var selected: [Entry] { entries.filter { selection.contains($0.id) } }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        phoneBody
        #endif
    }

    #if os(macOS)
    var macBody: some View {
        HSplitView {
            sidebar.frame(minWidth: 170, idealWidth: 190, maxWidth: 260)
            VStack(spacing: 0) {
                pathBar
                Divider()
                ErrorLine(text: error).padding(.horizontal).padding(.top, error == nil ? 0 : 6)
                table
                if !uploads.jobs.isEmpty { UploadsStrip(queue: uploads) }
                footer
            }
            .frame(minWidth: 520)
            .overlay {
                if dropTarget {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
                guard writable else { model.flash("You can't upload here.", error: true); return false }
                handleDrop(providers)
                return true
            }
        }
        .navigationTitle("Files")
        .subtitle(listing["name"].string ?? "")
        .searchable(text: $query, prompt: "Search this folder")
        .onSubmit(of: .search) { Task { await load() } }
        .onChange(of: query) { _, q in if q.isEmpty { Task { await load() } } }
        .toolbar { toolbar }
        .task { await loadPlaces(); await load() }
        .sheet(item: $preview) { e in PreviewSheet(entry: e, root: root) }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let e = renaming { rename(e) } }
            Button("Cancel", role: .cancel) {}
        }
    }
    #endif

    #if os(iOS)
    // ------------------------------------------------------------------ iPhone / iPad
    // One list instead of the Mac's sidebar + table: places in a menu,
    // a path you can tap back through, swipe to trash or rename, long-press
    // for everything else, Select for several at once.

    var phoneTitle: String {
        switch mode {
        case .trash: return "Trash"
        case .recents: return "Recents"
        case .folder:
            if let last = path.split(separator: "/").last { return String(last) }
            return root == "cloud" ? "Gateway storage" : "Mac backup"
        }
    }

    var phoneBody: some View {
        List(selection: $selection) {
            if mode == .folder && !path.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        Button(root == "cloud" ? "Gateway storage" : "Mac backup") { open(root: root, path: "") }
                        let parts = path.split(separator: "/").map(String.init)
                        ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            Button(p) { open(root: root, path: parts[0...i].joined(separator: "/")) }
                                .disabled(i == parts.count - 1)
                        }
                    }
                    .font(.footnote)
                    .buttonStyle(.borderless)
                }
                .listRowSeparator(.hidden)
            }
            if mode == .trash {
                Text("Items are deleted for good after \(listing["days"].int ?? 30) days · \(listing["total_label"].text)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error { ErrorLine(text: error) }
            ForEach(entries) { e in
                Button { if editMode == .inactive { activate(e) } } label: { phoneRow(e) }
                    .foregroundStyle(.primary)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if mode == .trash {
                            Button("Delete", role: .destructive) { emptyTrash([e]) }
                            Button("Put Back") { restore([e]) }.tint(.blue)
                        } else if writable || mode == .recents {
                            Button("Trash", role: .destructive) { trash([e]) }
                            Button("Rename") { newName = e.name; renaming = e }.tint(.orange)
                        }
                    }
                    .swipeActions(edge: .leading) {
                        if mode != .trash { Button("Save") { download([e]) }.tint(.blue) }
                    }
                    .contextMenu { menu(for: [e]) }
            }
        }
        .listStyle(.plain)
        .environment(\.editMode, $editMode)
        .overlay {
            if entries.isEmpty && !loading && error == nil {
                ContentUnavailableView(mode == .trash ? "Trash is empty" : (query.isEmpty ? "Empty folder" : "No matches"),
                                       systemImage: mode == .trash ? "trash" : "folder")
            }
        }
        .navigationTitle(phoneTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search this folder")
        .onSubmit(of: .search) { Task { await load() } }
        .onChange(of: query) { _, q in if q.isEmpty { Task { await load() } } }
        .refreshable { await loadPlaces(); await load() }
        .toolbar { phoneToolbar }
        .safeAreaInset(edge: .bottom) {
            if !uploads.jobs.isEmpty { UploadsStrip(queue: uploads) }
        }
        .task { await loadPlaces(); await load() }
        .sheet(item: $preview) { e in NavigationStack { PreviewSheet(entry: e, root: root) } }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, items in importPhotos(items) }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let e = renaming { rename(e) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    func phoneRow(_ e: Entry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: e.icon)
                .font(.title3)
                .foregroundStyle(e.isDir ? Color.accentColor : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.name).lineLimit(1)
                HStack(spacing: 6) {
                    if !(e.isDir && e.size < 0) { Text(Fmt.bytes(e.size)) }
                    Text(Fmt.date(e.mtime))
                    if mode == .trash, !e.json["from"].text.isEmpty { Text("from \(e.json["from"].text)") }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if e.isDir { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
        }
        .contentShape(Rectangle())
    }

    @ToolbarContentBuilder
    var phoneToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Section("Locations") {
                    ForEach(Array(places["locations"].array.enumerated()), id: \.offset) { _, l in
                        Button { if l["ok"].isTrue { open(root: l["id"].text, path: "") } } label: {
                            Label(l["ok"].isTrue ? "\(l["name"].text) · \(l["free_label"].text) free" : "\(l["name"].text) (offline)",
                                  systemImage: l["id"].text == "macbackup" ? "clock.arrow.circlepath" : "externaldrive.fill")
                        }
                        .disabled(!l["ok"].isTrue)
                    }
                }
                if !places["favorites"].array.isEmpty {
                    Section("Favorites") {
                        ForEach(Array(places["favorites"].array.enumerated()), id: \.offset) { _, f in
                            Button { open(root: f["root"].text, path: f["path"].text) } label: {
                                Label(f["name"].text, systemImage: favIcon(f["icon"].text))
                            }
                        }
                    }
                }
                Section {
                    Button { mode = .recents; selection = []; Task { await load() } } label: { Label("Recents", systemImage: "clock") }
                    Button { mode = .trash; selection = []; Task { await load() } } label: {
                        Label("Trash (\(places["trash"].int ?? 0))", systemImage: "trash")
                    }
                }
            } label: { Label("Places", systemImage: "sidebar.left") }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if mode == .trash {
                Button { emptyTrash(nil) } label: { Label("Empty Trash", systemImage: "trash.slash") }
                    .disabled(entries.isEmpty)
            } else if writable && editMode == .inactive {
                Menu {
                    Button { newFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                    Button { pickUpload() } label: { Label("Upload from Files", systemImage: "doc.badge.plus") }
                    Button { showPhotos = true } label: { Label("Upload Photos & Videos", systemImage: "photo.badge.plus") }
                } label: { Label("Add", systemImage: "plus") }
            }
            if mode != .trash && !entries.isEmpty {
                Button(editMode == .active ? "Done" : "Select") {
                    withAnimation { editMode = editMode == .active ? .inactive : .active }
                    if editMode == .inactive { selection = [] }
                }
            }
        }
        if editMode == .active {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { download(selected) } label: { Label("Save", systemImage: "square.and.arrow.down") }
                    .disabled(selected.isEmpty)
                Spacer()
                Text(selected.isEmpty ? "Select items" : "\(selected.count) selected").font(.footnote)
                Spacer()
                Button(role: .destructive) { trash(selected); editMode = .inactive } label: { Label("Trash", systemImage: "trash") }
                    .disabled(selected.isEmpty || !(writable || mode == .recents))
            }
        }
    }

    /// Photos and videos from the library: copied out to temporary files,
    /// then uploaded like any other file (chunked, resumable).
    func importPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        photoItems = []
        model.flash("Preparing \(items.count) item\(items.count == 1 ? "" : "s")…")
        Task { @MainActor in
            var urls: [URL] = []
            for it in items {
                if let m = try? await it.loadTransferable(type: PickedMedia.self) { urls.append(m.url) }
            }
            if urls.count < items.count { model.flash("\(items.count - urls.count) item(s) couldn't be read.", error: true) }
            if !urls.isEmpty { startUploads(urls) }
        }
    }
    #endif

    // ------------------------------------------------------------------ data

    func loadPlaces() async {
        places = (try? await model.api.request("GET", "/files/places")) ?? places
    }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            switch mode {
            case .trash:
                let j = try await model.api.request("GET", "/files/trash")
                listing = j
                entries = j["items"].array.map { Entry(json: $0) }
            case .recents:
                let j = try await model.api.request("GET", "/files/recents")
                listing = j
                entries = (j["entries"].array + j["items"].array).map { Entry(json: $0) }
            case .folder:
                if query.count >= 2 {
                    let j = try await model.api.request("GET", "/files/search", query: ["root": root, "path": path, "q": query])
                    entries = j["entries"].array.map { Entry(json: $0) }
                } else {
                    let j = try await model.api.request("GET", "/files/list", query: ["root": root, "path": path])
                    listing = j
                    entries = j["entries"].array.map { Entry(json: $0) }
                }
            }
            selection = selection.filter { id in entries.contains { $0.id == id } }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func open(root r: String, path p: String) {
        mode = .folder
        root = r
        path = p
        query = ""
        selection = []
        Task { await load() }
    }

    func activate(_ e: Entry) {
        if mode == .trash { return }
        if e.isDir {
            open(root: e.json["root"].string ?? root, path: e.id)
        } else {
            preview = e
            Task { try? await model.api.request("POST", "/files/opened", json: ["root": root, "path": e.id]) }
        }
    }

    #if os(macOS)
    // ------------------------------------------------------------------ sidebar

    var sidebar: some View {
        List {
            Section("Locations") {
                ForEach(Array(places["locations"].array.enumerated()), id: \.offset) { _, l in
                    Button {
                        if l["ok"].isTrue { open(root: l["id"].text, path: "") }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(l["name"].text, systemImage: l["id"].text == "macbackup" ? "clock.arrow.circlepath" : "externaldrive.fill")
                            if l["ok"].isTrue {
                                Text("\(l["free_label"].text) free").font(.caption2).foregroundStyle(.secondary)
                            } else {
                                Text(l["message"].string ?? "offline").font(.caption2).foregroundStyle(.red)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if !places["favorites"].array.isEmpty {
                Section("Favorites") {
                    ForEach(Array(places["favorites"].array.enumerated()), id: \.offset) { _, f in
                        Button { open(root: f["root"].text, path: f["path"].text) } label: {
                            Label(f["name"].text, systemImage: favIcon(f["icon"].text))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Section {
                Button { mode = .recents; selection = []; Task { await load() } } label: {
                    Label("Recents", systemImage: "clock")
                }.buttonStyle(.plain)
                Button { mode = .trash; selection = []; Task { await load() } } label: {
                    Label("Trash (\(places["trash"].int ?? 0))", systemImage: "trash")
                }.buttonStyle(.plain)
            }
        }
        .listStyle(.sidebar)
    }

    // ------------------------------------------------------------------ path bar

    var pathBar: some View {
        HStack(spacing: 4) {
            switch mode {
            case .trash:
                Label("Trash", systemImage: "trash").font(.headline)
                Text("· items are deleted for good after \(listing["days"].int ?? 30) days · \(listing["total_label"].text)")
                    .foregroundStyle(.secondary).font(.caption)
            case .recents:
                Label("Recents", systemImage: "clock").font(.headline)
            case .folder:
                Button(root == "cloud" ? "Gateway storage" : "Mac backup") { open(root: root, path: "") }
                    .linkButton()
                let parts = path.split(separator: "/").map(String.init)
                ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    Button(p) { open(root: root, path: parts[0...i].joined(separator: "/")) }.linkButton()
                }
                if !writable && !listing.isNull {
                    Pill(text: "read-only", color: .orange)
                }
            }
            Spacer()
            if loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // ------------------------------------------------------------------ table

    var table: some View {
        Table(entries, selection: $selection) {
            TableColumn("Name") { (e: Entry) in
                HStack(spacing: 6) {
                    Image(systemName: e.icon).foregroundStyle(e.isDir ? Color.accentColor : Color.secondary).frame(width: 18)
                    Text(e.name).lineLimit(1)
                    if mode == .trash, !e.json["from"].text.isEmpty {
                        Text("from \(e.json["from"].text)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .width(min: 220, ideal: 360)
            TableColumn("Size") { (e: Entry) in
                Text(e.isDir && e.size < 0 ? "—" : Fmt.bytes(e.size)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 70, ideal: 90)
            TableColumn("Kind") { (e: Entry) in Text(e.kind).foregroundStyle(.secondary) }
                .width(min: 80, ideal: 120)
            TableColumn(mode == .trash ? "Deleted" : "Modified") { (e: Entry) in
                Text(Fmt.date(e.mtime)).foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 160)
        }
        .contextMenu(forSelectionType: Entry.ID.self) { ids in
            menu(for: entries.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if let e = entries.first(where: { ids.contains($0.id) }) { activate(e) }
        }
        .overlay {
            if entries.isEmpty && !loading && error == nil {
                ContentUnavailableView(mode == .trash ? "Trash is empty" : (query.isEmpty ? "Empty folder" : "No matches"),
                                       systemImage: mode == .trash ? "trash" : "folder")
            }
        }
    }

    var footer: some View {
        HStack {
            Text("\(entries.count) item\(entries.count == 1 ? "" : "s")" + (listing["truncated"].isTrue ? " (first \(entries.count) of \(listing["count"].text))" : ""))
            if let u = listing["usage"]["free_label"].string { Text("· \(u) free") }
            Spacer()
            if !selection.isEmpty { Text("\(selection.count) selected") }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    @ToolbarContentBuilder
    var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { goUp() } label: { Label("Enclosing Folder", systemImage: "chevron.up") }
                .disabled(mode != .folder || path.isEmpty)
                .keyboardShortcut(.upArrow, modifiers: .command)
        }
        ToolbarItemGroup {
            if mode == .trash {
                Button { emptyTrash(nil) } label: { Label("Empty Trash", systemImage: "trash.slash") }
                    .disabled(entries.isEmpty)
            } else {
                Button { newFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                    .disabled(!writable).keyboardShortcut("n", modifiers: [.command, .shift])
                Button { pickUpload() } label: { Label("Upload", systemImage: "square.and.arrow.up") }
                    .disabled(!writable)
                Button { download(selected) } label: { Label("Download", systemImage: "square.and.arrow.down") }
                    .disabled(selected.isEmpty)
                Button(role: .destructive) { trash(selected) } label: { Label("Move to Trash", systemImage: "trash") }
                    .disabled(selected.isEmpty || !(writable || mode == .recents))
                    .keyboardShortcut(.delete, modifiers: .command)
            }
            Button { Task { await loadPlaces(); await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
        }
    }

    #endif

    func favIcon(_ s: String) -> String {
        switch s {
        case "down": return "arrow.down.circle"
        case "film": return "film"
        case "tv": return "tv"
        case "play": return "play.rectangle"
        case "home": return "house"
        case "photo": return "photo"
        case "music": return "music.note"
        default: return "folder"
        }
    }

    @ViewBuilder
    func menu(for items: [Entry]) -> some View {
        if mode == .trash {
            Button("Put Back") { restore(items) }
            Button("Delete Immediately…", role: .destructive) { emptyTrash(items) }
        } else if !items.isEmpty {
            if items.count == 1, let e = items.first {
                Button(e.isDir ? "Open" : "Preview") { activate(e) }
            }
            Button("Download") { download(items) }
            if writable || mode == .recents {
                if items.count == 1, let e = items.first {
                    Button("Rename…") { newName = e.name; renaming = e }
                }
                Button("Duplicate") { copy(items) }
                Divider()
                Button("Move to Trash", role: .destructive) { trash(items) }
            }
            Divider()
            Button("Copy Path") { Platform.copy(items.map(\.id).joined(separator: "\n")) }
            if items.count == 1, let e = items.first, !e.isDir {
                Button("SHA-256…") { hash(e) }
            }
        }
    }

    func goUp() {
        var parts = path.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        open(root: root, path: parts.joined(separator: "/"))
    }

    // ------------------------------------------------------------------ actions

    func newFolder() {
        model.run {
            let j = try await model.api.action("POST", "/files/mkdir",
                                               json: ["root": root, "path": path, "name": "untitled folder"])
            await load()
            if let e = entries.first(where: { $0.id == j["path"].text }) { newName = e.name; renaming = e }
        }
    }

    func rename(_ e: Entry) {
        let n = newName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != e.name else { return }
        model.run("Renamed.") {
            try await model.api.action("POST", "/files/rename", json: ["root": root, "path": e.id, "name": n])
            await load()
        }
    }

    func trash(_ items: [Entry]) {
        guard !items.isEmpty else { return }
        model.run("Moved \(items.count) item\(items.count == 1 ? "" : "s") to the Trash.") {
            let j = try await model.api.action("POST", "/files/trash", json: ["root": root, "paths": items.map(\.id)])
            let errs = j["errors"].array.map(\.text)
            if !errs.isEmpty { model.flash(errs.joined(separator: " · "), error: true) }
            selection = []
            await loadPlaces(); await load()
        }
    }

    func restore(_ items: [Entry]) {
        model.run("Put back.") {
            try await model.api.action("POST", "/files/trash/restore", json: ["ids": items.map { $0.json["id"].text }])
            await loadPlaces(); await load()
        }
    }

    func emptyTrash(_ items: [Entry]?) {
        model.run {
            guard await Platform.confirm(items == nil ? "Empty the Trash?" : "Delete \(items!.count) item(s) for good?",
                                         "This can't be undone.", button: "Delete") else { return }
            var body: [String: Any] = [:]
            if let items { body["ids"] = items.map { $0.json["id"].text } }
            let j = try await model.api.action("POST", "/files/trash/empty", json: body)
            model.flash("Deleted \(j["deleted"].text) item(s) · \(j["freed_label"].text) freed")
            await loadPlaces(); await load()
        }
    }

    func copy(_ items: [Entry]) {
        model.run("Duplicated.") {
            try await model.api.action("POST", "/files/copy", json: ["root": root, "paths": items.map(\.id)])
            await load()
        }
    }

    func hash(_ e: Entry) {
        model.run {
            let j = try await model.api.request("GET", "/files/hash", query: ["root": root, "path": e.id])
            let h = j["sha256"].string ?? j["hash"].string ?? j.pretty
            Platform.copy(h)
            model.flash("SHA-256 copied: \(h.prefix(16))…")
        }
    }

    func download(_ items: [Entry]) {
        guard !items.isEmpty else { return }
        let single = items.count == 1 && !items[0].isDir
        let name = single ? items[0].name : (items.count == 1 ? items[0].name : "Files") + ".zip"
        model.run(Platform.isMac ? "Saved \(name)." : nil) {
            try await Platform.save(name: name) { dest in
                if single {
                    try await model.api.download("/files/download", query: ["root": root, "path": items[0].id], to: dest)
                } else {
                    try await model.api.download("/files/zip", query: ["root": root],
                                                 queryItems: items.map { URLQueryItem(name: "p", value: $0.id) }, to: dest)
                }
            }
        }
    }

    // ------------------------------------------------------------------ uploads

    func pickUpload() {
        Task {
            // v3.6: whole folders too (Mac)
            let urls = await Platform.pickFiles(types: [.item], multiple: true, folders: true, prompt: "Upload")
            if !urls.isEmpty { startUploads(urls) }
        }
    }

    func handleDrop(_ providers: [NSItemProvider]) {
        for p in providers {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in startUploads([url]) }
            }
        }
    }

    /// Files go straight into the queue. Folders are recreated on the server
    /// (with every subfolder, empty ones included) and their files queued
    /// into the matching places.
    func startUploads(_ urls: [URL]) {
        guard let target = listing["abs"].string, mode == .folder else {
            model.flash("Open a folder in Gateway storage first.", error: true)
            return
        }
        let here = path
        Task { @MainActor in
            do {
                for u in urls {
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
                    if !isDir.boolValue {
                        uploads.add(u, target: target)
                        continue
                    }
                    let (dirs, files) = Self.walk(u)
                    let top = u.lastPathComponent
                    model.flash("Creating \(dirs.count + 1) folder(s) for “\(top)”…")
                    try await model.api.action("POST", "/files/mkdir", json: ["root": root, "path": here, "name": top, "exist_ok": true])
                    for d in dirs {                                     // parents first
                        let parent = ([here, top] + d.split(separator: "/").dropLast().map(String.init))
                            .filter { !$0.isEmpty }.joined(separator: "/")
                        try await model.api.action("POST", "/files/mkdir",
                                                   json: ["root": root, "path": parent,
                                                          "name": (d as NSString).lastPathComponent, "exist_ok": true])
                    }
                    for (file, relDir) in files {
                        uploads.add(file, target: target + "/" + top + (relDir.isEmpty ? "" : "/" + relDir))
                    }
                }
            } catch {
                model.flash(error.localizedDescription, error: true)
            }
            await load()
            await uploads.run(api: model.api)
            await load()
            await loadPlaces()
            if uploads.failed > 0 { model.flash("\(uploads.failed) upload(s) failed.", error: true) }
        }
    }

    /// (subfolders, (file, its folder)) under `root`, as paths relative to
    /// it; hidden files and Finder clutter left out.
    static func walk(_ root: URL) -> ([String], [(URL, String)]) {
        var dirs: [String] = [], files: [(URL, String)] = []
        let base = root.standardizedFileURL.path
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                      options: [.skipsHiddenFiles]) else { return ([], []) }
        for case let u as URL in en {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if v?.isSymbolicLink == true { continue }
            let full = u.standardizedFileURL.path
            guard full.hasPrefix(base + "/") else { continue }
            let rel = String(full.dropFirst(base.count + 1))
            if v?.isDirectory == true {
                dirs.append(rel)
            } else if u.lastPathComponent != ".DS_Store" {
                files.append((u, (rel as NSString).deletingLastPathComponent))
            }
        }
        return (dirs.sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }, files)
    }
}

// ---------------------------------------------------------------------- upload queue

@MainActor
@Observable
final class UploadQueue {
    final class Job: Identifiable {
        let id = UUID()
        let url: URL
        let target: String
        var sent: Int64 = 0
        var size: Int64 = 0
        var state = "queued"            // queued · sending · done · error
        var message = ""
        var started = Date()
        init(url: URL, target: String) { self.url = url; self.target = target }
    }

    var jobs: [Job] = []
    var running = false
    var tick = 0                         // bumps on progress so views redraw
    var failed: Int { jobs.filter { $0.state == "error" }.count }

    func add(_ url: URL, target: String) {
        let j = Job(url: url, target: target)
        j.size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        jobs.append(j)
    }

    func run(api: APIClient) async {
        guard !running else { return }
        running = true
        defer { running = false }
        while let j = jobs.first(where: { $0.state == "queued" }) {
            j.state = "sending"
            j.started = Date()
            tick += 1
            do {
                try await upload(j, api: api)
                j.state = "done"
            } catch {
                j.state = "error"
                j.message = error.localizedDescription
            }
            tick += 1
        }
        try? await Task.sleep(for: .seconds(4))
        jobs.removeAll { $0.state == "done" }
    }

    /// The server's resumable upload: begin → chunks (with the offset the
    /// server has) → finish (it hashes the file).
    private func upload(_ j: Job, api: APIClient) async throws {
        _ = try await Uploader.upload(file: j.url, size: j.size, target: j.target, replace: false, api: api,
                                      progress: { sent in
                                          j.sent = sent
                                          self.tick += 1
                                      })
    }
}

@MainActor
struct UploadsStrip: View {
    var queue: UploadQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let _ = queue.tick
            ForEach(queue.jobs) { j in
                HStack {
                    Image(systemName: j.state == "done" ? "checkmark.circle.fill" : j.state == "error" ? "xmark.octagon.fill" : "arrow.up.circle")
                        .foregroundStyle(j.state == "done" ? Color.green : j.state == "error" ? Color.red : Color.accentColor)
                    Text(j.url.lastPathComponent).lineLimit(1)
                    ProgressView(value: Double(j.sent), total: Double(max(j.size, 1))).frame(width: Platform.isMac ? 160 : 80)
                    Text(status(j)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(.bar)
    }

    func status(_ j: UploadQueue.Job) -> String {
        switch j.state {
        case "done": return "done"
        case "error": return j.message
        case "queued": return "waiting"
        default:
            let secs = max(Date().timeIntervalSince(j.started), 0.1)
            return "\(Fmt.bytes(Double(j.sent))) of \(Fmt.bytes(Double(j.size))) · \(Fmt.rate(Double(j.sent) / secs))"
        }
    }
}

// ---------------------------------------------------------------------- preview

@MainActor
struct PreviewSheet: View {
    let entry: FilesView.Entry
    let root: String
    @ViewEnvironment(AppModel.self) private var model
    @ViewEnvironment(\.dismiss) private var dismiss
    @ViewState private var image: PlatformImage?
    @ViewState private var text: String?
    @ViewState private var player: AVPlayer?
    @ViewState private var info: JSON = .null
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: entry.icon)
                Text(entry.name).font(.headline).lineLimit(1)
                Spacer()
                Button(Platform.isMac ? "Download…" : "Save…") { download() }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Group {
                if let player {
                    VideoPlayer(player: player).frame(minHeight: 360)
                } else if let image {
                    Image(platformImage: image).resizable().scaledToFit().frame(maxHeight: 520)
                } else if let text {
                    ScrollView { Text(text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(minHeight: 300)
                } else if let error {
                    ErrorLine(text: error)
                } else {
                    VStack(alignment: .leading) {
                        Image(systemName: entry.icon).font(.system(size: 64)).foregroundStyle(.secondary)
                        Text("No preview for this kind of file.").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            Divider()
            KV("Size", Fmt.bytes(entry.size))
            KV("Kind", entry.kind)
            KV("Modified", Fmt.date(entry.mtime))
            if !info["info"].isNull { JSONTree(json: info["info"], label: "More") }
        }
        .padding(16)
        .macFrame(minWidth: 620, minHeight: 420)
        .task { await load() }
        .onDisappear { player?.pause() }
    }

    func load() async {
        info = (try? await model.api.request("GET", "/files/info", query: ["root": root, "path": entry.id])) ?? .null
        let abs = entry.json["abs"].string
        do {
            if entry.json["inline"].isTrue, let abs {
                let (url, headers) = try await model.api.streamRequest("/media/stream", query: ["path": abs])
                let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player = p
                p.play()
            } else if entry.json["thumb"].isTrue, let abs {
                let d = try await model.api.data("/media/thumb", query: ["path": abs, "s": "preview",
                                                                        "v": String(Int(entry.mtime))])
                image = PlatformImage(data: d)
            } else if entry.json["text"].isTrue {
                let j = try await model.api.request("GET", "/files/peek", query: ["root": root, "path": entry.id])
                text = j["text"].text
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func download() {
        model.run(Platform.isMac ? "Saved \(entry.name)." : nil) {
            try await Platform.save(name: entry.name) { dest in
                try await model.api.download("/files/download", query: ["root": root, "path": entry.id], to: dest)
            }
        }
    }
}

#if os(iOS)
/// A photo or video from the library, as a file we can upload.
struct PickedMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { r in PickedMedia(url: try copy(r.file)) }
        FileRepresentation(importedContentType: .image) { r in PickedMedia(url: try copy(r.file)) }
    }

    static func copy(_ src: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("uploads/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(src.lastPathComponent)
        try FileManager.default.copyItem(at: src, to: dest)
        return dest
    }
}
#endif
