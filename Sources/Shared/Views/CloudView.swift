import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The Cloud folder (OneDrive-style): a folder on this Mac that stays in
/// two-way sync with a folder on the server.
@MainActor
struct CloudView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var localPath = CloudSync.defaultLocal
    @ViewState private var remotePath = ""
    @ViewState private var homeHint = ""

    var cloud: CloudSync { model.cloud }

    var body: some View {
        Page(title: "Cloud folder", subtitle: cloud.config.enabled ? cloud.status : "Off") {
            if cloud.config.enabled { syncing } else { setup }
        }
        .task { await prepare() }
    }

    func prepare() async {
        if !cloud.config.remotePath.isEmpty {
            remotePath = cloud.config.remotePath
            localPath = cloud.config.localPath.isEmpty ? CloudSync.defaultLocal : cloud.config.localPath
            return
        }
        // Users sync inside their own folder; the admin gets "Cloud" at the top.
        let places = (try? await model.api.request("GET", "/files/places")) ?? .null
        if let home = places["home"].string, !home.isEmpty {
            remotePath = home + "/Cloud"
            homeHint = "User accounts can only write inside their own folder (\(home))."
        } else {
            remotePath = "Cloud"
            homeHint = "Your old Syncthing folder is “Sync” — choose it here to keep using those files."
        }
    }

    // ------------------------------------------------------------------ setup
    var setup: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: "Your files, on this \(Platform.noun) and the server", icon: "icloud") {
                Text("A folder on this \(Platform.noun) that stays in sync with a folder on your server — like OneDrive. Put files in it and they upload; change them on the server (or another Mac) and they come down. Works at home, over Tailscale and over the public portal.")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Label("Deleted here → the server's Trash (30 days). Deleted on the server → this \(Platform.noun)'s Trash.", systemImage: "trash")
                    Label("Replaced files keep their old version in the server's Trash.", systemImage: "clock.arrow.circlepath")
                    Label("Changed in both places → both copies kept.", systemImage: "doc.on.doc")
                    Label("Lots of deletions at once wait for you to confirm.", systemImage: "hand.raised")
                }
                .font(.callout)
            }
            Card(title: "Set up", icon: "gearshape") {
                Form {
                    #if os(macOS)
                    HStack {
                        TextField("Folder on this \(Platform.noun)", text: $localPath)
                        Button("Choose…") { chooseLocal() }
                    }
                    #else
                    LabeledContent("On this \(Platform.noun)", value: "Files › On My \(Platform.noun) › Home Server › Cloud")
                    #endif
                    TextField("Folder on the server (in Gateway storage)", text: $remotePath)
                    if !homeHint.isEmpty { Text(homeHint).font(.caption).foregroundStyle(.secondary) }
                }
                .formStyle(.grouped)
                HStack {
                    Spacer()
                    Button {
                        cloud.enable(local: localPath, remote: remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
                                     api: model.api)
                    } label: { Label("Start syncing", systemImage: "arrow.triangle.2.circlepath") }
                    .buttonStyle(.borderedProminent)
                    .disabled(localPath.isEmpty || remotePath.isEmpty)
                }
            }
        }
    }

    #if os(macOS)
    func chooseLocal() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "Use this folder"
        if p.runModal() == .OK, let u = p.url { localPath = u.path }
    }
    #endif

    // ------------------------------------------------------------------ running
    var syncing: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: cloud.status, icon: cloud.busy ? "arrow.triangle.2.circlepath" : "checkmark.icloud") {
                HStack(spacing: 10) {
                    if cloud.busy { ProgressView().controlSize(.small) }
                    Text(cloud.detail).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if let d = cloud.lastSync {
                        Text("last sync \(d.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let c = cloud.current, c.total > 0 {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.name).font(.caption).lineLimit(1)
                        ProgressView(value: Double(c.done), total: Double(c.total))
                        Text("\(Fmt.bytes(Double(c.done))) of \(Fmt.bytes(Double(c.total))) — resumes here if the connection drops")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                KV("In sync", "\(cloud.syncedCount) items")
                KV("On this \(Platform.noun)", cloud.localURL.path)
                KV("On the server", "Gateway storage/\(cloud.config.remotePath)")
                HStack {
                    Button { Platform.reveal(cloud.localURL) } label: { Label(Platform.isMac ? "Open in Finder" : "Open in Files", systemImage: "folder") }
                    Button { cloud.syncNow() } label: { Label("Sync now", systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r", modifiers: .command)
                    Spacer()
                    if cloud.running {
                        Button("Pause") { cloud.stop() }
                    } else {
                        Button("Resume") { cloud.start(api: model.api) }
                    }
                    Button("Turn off…", role: .destructive) { turnOff() }
                }
                Text(Platform.isMac ? "Tip: drag the folder into Finder's sidebar to keep it one click away."
                     : "It syncs while the app is open. The folder is in the Files app under On My \(Platform.noun) › Home Server.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let p = cloud.pendingDeletes {
                Card(title: "Delete \(p.local.count + p.remote.count) items?", icon: "exclamationmark.triangle.fill") {
                    Text("A lot of files were deleted at once. If you meant it, delete them on the other side too; otherwise bring them back.")
                    if !p.remote.isEmpty { Text("Deleted on this \(Platform.noun) (\(p.remote.count)): " + p.remote.prefix(5).joined(separator: ", ") + (p.remote.count > 5 ? "…" : "")).font(.caption) }
                    if !p.local.isEmpty { Text("Deleted on the server (\(p.local.count)): " + p.local.prefix(5).joined(separator: ", ") + (p.local.count > 5 ? "…" : "")).font(.caption) }
                    HStack {
                        Button("Bring them back") { cloud.restoreDeletes() }
                        Button("Delete them", role: .destructive) { cloud.approveDeletes() }
                    }
                }
            }
            if !cloud.failureList.isEmpty {
                Card(title: "Will retry", icon: "clock.arrow.circlepath") {
                    ForEach(Array(cloud.failureList.prefix(30).enumerated()), id: \.offset) { _, f in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.0).font(.caption.weight(.medium)).lineLimit(1)
                            Text("\(f.1) · next try \(f.2.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Button("Retry now") { cloud.syncNow() }
                }
            }
            if !cloud.unsupported.isEmpty {
                Card(title: "Not synced — rename these", icon: "textformat") {
                    Text("The server can't store these names exactly, so they stay on this \(Platform.noun) only.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(cloud.unsupported.prefix(30).enumerated()), id: \.offset) { _, n in
                        Text(n).font(.caption)
                    }
                }
            }
            Card(title: "Activity", icon: "list.bullet") {
                if cloud.log.isEmpty { Text("Nothing yet.").foregroundStyle(.secondary) }
                ForEach(Array(cloud.log.prefix(60).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption.monospaced()).lineLimit(1)
                }
            }
        }
    }

    func turnOff() {
        Task {
            if await Platform.confirm("Stop syncing the Cloud folder?",
                                      "Both copies stay where they are — nothing is deleted. Turning it on again later compares the two folders without deleting anything.",
                                      button: "Stop syncing") { cloud.disable() }
        }
    }
}
