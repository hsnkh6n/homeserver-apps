import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct DownloadsView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var d: JSON = .null
    @ViewState private var error: String?
    @ViewState private var links = ""
    @ViewState private var name = ""
    @ViewState private var dest = UserDefaults.standard.string(forKey: "dl-dest") ?? "auto"
    @ViewState private var filter = "all"
    @ViewState private var limDown = ""
    @ViewState private var limUp = ""
    @ViewState private var showSettings = false
    @ViewState private var engine: JSON = .null

    static let group = ["active": "active", "seeding": "active", "waiting": "queued", "paused": "queued",
                        "complete": "done", "removed": "done", "error": "error"]
    static let label = ["active": "Downloading", "seeding": "Seeding", "waiting": "Queued", "paused": "Paused",
                        "complete": "Done", "removed": "Removed", "error": "Failed"]

    func grp(_ i: JSON) -> String {
        (i["sched"].text == "scheduled" && i["status"].text == "paused") ? "queued" : (Self.group[i["status"].text] ?? "done")
    }

    var items: [JSON] { d["items"].array.filter { filter == "all" || grp($0) == filter } }

    var body: some View {
        Page(title: "Downloads", subtitle: d["stat"]["active"].int.map { $0 > 0 ? "\($0) active" : "" } ?? "") {
            ErrorLine(text: error ?? (d["ok"].bool == false ? d["message"].string : nil))
            stats
            add
            HStack {
                Picker("", selection: $filter) {
                    Text("All").tag("all"); Text("Active").tag("active"); Text("Queued").tag("queued")
                    Text("Done").tag("done"); Text("Failed").tag("error")
                }
                .pickerStyle(.segmented).frame(maxWidth: 420)
                Spacer()
                AsyncButton(title: "Pause all", icon: "pause") { try await all("pause-all") }
                AsyncButton(title: "Resume all", icon: "play") { try await all("resume-all") }
                AsyncButton(title: "Clear finished", icon: "checkmark.circle") { try await all("clear") }
            }
            if items.isEmpty {
                ContentUnavailableView(d["items"].array.isEmpty ? "No downloads yet" : "Nothing in this view",
                                       systemImage: "arrow.down.circle",
                                       description: Text("Paste a link, a magnet or add a .torrent above."))
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, i in row(i) }
            DisclosureGroup("Speed limits, schedule and engine", isExpanded: $showSettings) { settings }
        }
        .poll(every: 2) { await load() }
    }

    func load() async {
        do {
            d = try await model.api.request("GET", "/downloads/list")
            error = nil
            if limDown.isEmpty { limDown = d["limits"]["down"].text; limUp = d["limits"]["up"].text }
        } catch AppError.api(_, _, let m, let body) {
            d = body
            error = m
        } catch {
            self.error = error.localizedDescription
        }
    }

    var stats: some View {
        HStack(spacing: 28) {
            stat("↓", Fmt.rate(d["stat"]["down"].double), .green)
            stat("↑", Fmt.rate(d["stat"]["up"].double), .orange)
            stat("Active", d["stat"]["active"].text, .primary)
            stat("Waiting", d["stat"]["waiting"].text, .primary)
            stat("Free", d["disk"]["free"].string ?? "—", .primary)
            Spacer()
        }
    }

    func stat(_ k: String, _ v: String, _ c: Color) -> some View {
        VStack(alignment: .leading) {
            Text(v).font(.title2.monospacedDigit()).foregroundStyle(c)
            Text(k).font(.caption).foregroundStyle(.secondary)
        }
    }

    var add: some View {
        Card(title: "Add", icon: "plus.circle") {
            TextEditor(text: $links)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 60, maxHeight: 110)
                .overlay(alignment: .topLeading) {
                    if links.isEmpty {
                        Text("Links, magnets or video page URLs — one per line").foregroundStyle(.tertiary).padding(6)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
            HStack {
                Picker("Save to", selection: $dest) {
                    Text("Automatic").tag("auto")
                    ForEach(d["destinations"].object.keys.sorted().filter { $0 != "auto" }, id: \.self) { k in
                        Text(d["destinations"][k].text).tag(k)
                    }
                }
                .frame(maxWidth: 260)
                .onChange(of: dest) { _, v in UserDefaults.standard.set(v, forKey: "dl-dest") }
                TextField("Name (optional)", text: $name).frame(maxWidth: 220)
                Spacer()
                Button { pickTorrent() } label: { Label(".torrent…", systemImage: "doc.badge.plus") }
                AsyncButton(title: "Download", icon: "arrow.down.circle.fill") {
                    let j = try await model.api.request("POST", "/downloads/add",
                                                        json: ["links": links, "dest": dest, "name": name])
                    let msg = ([j["message"].text] + j["errors"].array.map(\.text)).filter { !$0.isEmpty }.joined(separator: " · ")
                    model.flash(msg.isEmpty ? "Added." : msg, error: j["ok"].bool == false)
                    if j["ok"].isTrue { links = ""; name = "" }
                    await load()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(links.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    func pickTorrent() {
        model.run {
            guard let url = await Platform.pickFiles(types: [UTType(filenameExtension: "torrent") ?? .data]).first,
                  let data = try? Data(contentsOf: url) else { return }
            let j = try await model.api.request("POST", "/downloads/torrent", form: ["dest": dest],
                                                files: [FilePart(field: "torrent", filename: url.lastPathComponent, data: data,
                                                                 mime: "application/x-bittorrent")])
            model.flash(j["message"].string ?? "Added.", error: j["ok"].bool == false)
            await load()
        }
    }

    func all(_ action: String) async throws {
        let j = try await model.api.request("POST", "/downloads/\(action)", json: [:])
        model.flash(j["message"].string ?? "Done.", error: j["ok"].bool == false)
        await load()
    }

    func act(_ i: JSON, _ action: String, extra: [String: Any] = [:]) async throws {
        var body: [String: Any] = ["gid": i["gid"].text]
        body.merge(extra) { $1 }
        let j = try await model.api.request("POST", "/downloads/\(action)", json: body)
        if j["ok"].bool == false { throw AppError.message(j["message"].string ?? "That didn't work.") }
        await load()
    }

    func row(_ i: JSON) -> some View {
        let st = i["status"].text
        let scheduled = i["sched"].text == "scheduled" && st == "paused"
        let g = grp(i)
        let icon = ["torrent": "link", "direct": "arrow.down", "video": "play.rectangle"][i["kind"].text] ?? "arrow.down"
        var meta: [String] = []
        if st == "active" { meta.append(Fmt.rate(i["down"].double) + (i["eta"].isNull ? "" : " · \(Fmt.duration(i["eta"].double)) left")) }
        if st == "seeding" { meta.append("↑ \(Fmt.rate(i["up"].double)) · sorted after seeding") }
        meta.append("\(i["done_label"].text) of \(i["total_label"].text)")
        if scheduled { meta.insert("waiting for the \(d["settings"]["window_start"].text) off-peak window", at: 0) }
        if i["torrent"].isTrue && (st == "active" || st == "seeding") {
            meta.append("\(i["connections"].text) peers" + (i["seeders"].isNull ? "" : ", \(i["seeders"].text) seeds"))
        }
        let source = i["source"].text.hasPrefix("inbox:") ? String(i["source"].text.dropFirst(6)) : ""
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title3).frame(width: 26).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(i["name"].text).font(.body.weight(.medium)).lineLimit(1).help(i["url"].string ?? i["path"].text)
                    if !source.isEmpty { Pill(text: "📱 \(source)") }
                    Pill(text: d["destinations"][i["dest"].text].string ?? "Other")
                    Pill(text: scheduled ? "Scheduled" : (Self.label[st] ?? st),
                         color: g == "error" ? .red : g == "active" ? .green : g == "queued" ? .orange : .secondary)
                }
                ProgressView(value: st == "complete" ? 100 : (i["pct"].double ?? 0), total: 100)
                    .tint(g == "error" ? Color.red : (st == "paused" || st == "waiting") ? Color.gray : Color.accentColor)
                Text(i["error"].string ?? meta.joined(separator: " · ")).font(.caption)
                    .foregroundStyle(i["error"].isNull ? Color.secondary : Color.red)
                if let o = i["organized_rel"].string ?? i["organized"].string, !o.isEmpty {
                    Text("✓ Sorted → \(o)").font(.caption).foregroundStyle(.green)
                } else if let e = i["organize_error"].string {
                    Text("Not sorted: \(e)").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            HStack(spacing: 6) {
                if scheduled { AsyncButton(title: "Start now") { try await act(i, "start-now") } }
                else if i["kind"].text != "video" && (st == "active" || st == "waiting") {
                    AsyncButton(title: "Pause") { try await act(i, "pause") }
                }
                if st == "paused" && !scheduled { AsyncButton(title: "Resume") { try await act(i, "resume") } }
                if i["kind"].text == "video" && (st == "active" || st == "waiting") {
                    AsyncButton(title: "Cancel") { try await act(i, "cancel") }
                }
                if st == "error" && !i["torrent"].isTrue { AsyncButton(title: "Retry") { try await act(i, "retry") } }
                if st == "error" && i["kind"].text == "video" {
                    AsyncButton(title: "As direct link") { try await act(i, "retry-direct") }
                }
                Menu {
                    Button("Remove from list") { model.run("Removed.") { try await act(i, "remove", extra: ["delete_files": false]) } }
                    Button("Remove and delete its files", role: .destructive) {
                        model.run("Removed with its files.") { try await act(i, "remove", extra: ["delete_files": true]) }
                    }
                } label: { Image(systemName: "xmark") }
                .borderlessMenu().frame(width: 30)
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    var settings: some View {
        let s = d["settings"]
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Download limit (e.g. 2M, 0 = none)", text: $limDown).frame(maxWidth: 220)
                TextField("Upload limit", text: $limUp).frame(maxWidth: 160)
                AsyncButton(title: "Apply limits") {
                    let j = try await model.api.request("POST", "/downloads/limits", json: ["down": limDown.isEmpty ? "0" : limDown,
                                                                                             "up": limUp.isEmpty ? "0" : limUp])
                    model.flash(j["ok"].isTrue ? "Speed limits updated." : (j["message"].string ?? "Couldn't set them."),
                                error: !j["ok"].isTrue)
                }
            }
            if model.isAdmin {
                DownloadScheduleEditor(settings: s) { await load() }
                HStack {
                    Text("Video downloader: \(engine["version"].string ?? "?")\(engine["updating"].isTrue ? " (updating…)" : "")")
                        .foregroundStyle(.secondary)
                    AsyncButton(title: "Update yt-dlp") {
                        try await model.api.action("POST", "/downloads/engine-update", json: [:])
                        model.flash("Updating the video downloader…")
                    }
                }
                .task { engine = (try? await model.api.request("GET", "/downloads/engine")) ?? .null }
            }
        }
        .padding(.top, 6)
    }
}

@MainActor
struct DownloadScheduleEditor: View {
    let settings: JSON
    var reload: () async -> Void
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var enabled = false
    @ViewState private var threshold = ""
    @ViewState private var start = ""
    @ViewState private var end = ""
    @ViewState private var pauseOutside = false
    @ViewState private var organize = false
    @ViewState private var filled = false

    var body: some View {
        Form {
            Toggle("Hold big downloads for the off-peak window", isOn: $enabled)
            TextField("Big means at least (GB)", text: $threshold)
            HStack {
                TextField("Window starts (HH:MM)", text: $start)
                TextField("ends", text: $end)
            }
            Toggle("Pause scheduled downloads outside the window", isOn: $pauseOutside)
            Toggle("Sort finished downloads into the media library (Jellyfin)", isOn: $organize)
            AsyncButton(title: "Save schedule") {
                try await model.api.action("POST", "/downloads/settings", json: [
                    "schedule_enabled": enabled, "threshold_gb": threshold, "window_start": start, "window_end": end,
                    "pause_outside": pauseOutside, "organize_enabled": organize,
                ])
                model.flash("Download settings saved.")
                await reload()
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: fill)
        .onChange(of: settings) { _, _ in if !filled { fill() } }
    }

    func fill() {
        guard !settings.isNull else { return }
        enabled = settings["schedule_enabled"].isTrue
        threshold = settings["threshold_gb"].text
        start = settings["window_start"].text
        end = settings["window_end"].text
        pauseOutside = settings["pause_outside"].isTrue
        organize = settings["organize_enabled"].isTrue
        filled = true
    }
}
