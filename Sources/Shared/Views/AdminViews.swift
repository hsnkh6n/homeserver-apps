import SwiftUI
import UniformTypeIdentifiers

// MARK: - Network

@MainActor
struct NetworkView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var devs: JSON = .null
    @ViewState private var traffic: JSON = .null
    @ViewState private var filter = "all"
    @ViewState private var error: String?

    struct Row: Identifiable { let j: JSON; let id = UUID() }

    var body: some View {
        Page(title: "Network", subtitle: "\(devs["counts"]["online"].text) online", refresh: load) {
            ErrorLine(text: error)
            Picker("", selection: $filter) {
                Text("All").tag("all"); Text("LAN").tag("LAN"); Text("Tailscale").tag("Tailscale")
            }
            .pickerStyle(.segmented).frame(maxWidth: 300)
            let rows = devs["devices"].array.filter { filter == "all" || $0["kind"].text == filter }.map { Row(j: $0) }
            Table(rows) {
                TableColumn("") { (r: Row) in Circle().fill(r.j["online"].isTrue ? Color.green : Color.gray).frame(width: 8, height: 8) }
                    .width(16)
                TableColumn("Name") { (r: Row) in Text("\(r.j["icon"].text) \(r.j["name"].text)") }
                TableColumn("Address") { (r: Row) in Text(r.j["ip"].text).textSelection(.enabled).monospacedDigit() }
                TableColumn("Kind") { (r: Row) in Text(r.j["kind"].text) }
                TableColumn("Detail") { (r: Row) in Text(r.j["detail"].text).foregroundStyle(.secondary) }
            }
            .frame(minHeight: 320)
            if !traffic.isNull { JSONTree(json: traffic, label: "Internet traffic per device (today)") }
        }
        .task { await load() }
    }

    func load() async {
        do {
            devs = try await model.api.request("GET", "/devices")
            error = nil
        } catch { self.error = error.localizedDescription }
        traffic = (try? await model.api.request("GET", "/stats/devices", query: ["days": "1"])) ?? traffic
    }
}

// MARK: - VPN

@MainActor
struct VPNView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var st: JSON = .null
    @ViewState private var error: String?
    @ViewState private var peerName = ""
    @ViewState private var qr: PlatformImage?

    var body: some View {
        let ts = st["tailscale"], wg = st["wireguard"]
        Page(title: "VPN", subtitle: ts["connected"].isTrue ? "Tailscale connected" : "", refresh: load) {
            ErrorLine(text: error)
            Card(title: "Tailscale", icon: "point.3.filled.connected.trianglepath.dotted") {
                KV("State", ts["connected"].isTrue ? "connected" : ts["state"].text,
                   color: ts["connected"].isTrue ? .green : .orange)
                KV("This server", "\(ts["self_name"].text) · \(ts["self_ip"].text)")
                KV("Tailnet", ts["tailnet"].string ?? "—")
                KV("Exit node", ts["exit_approved"].isTrue ? "approved" : "not approved in the admin console")
                if let url = ts["login_url"].string, !url.isEmpty {
                    Button("Finish signing in to Tailscale…") { Platform.open(URL(string: url)!) }
                }
                HStack {
                    if ts["connected"].isTrue {
                        AsyncButton(title: "Disconnect", role: .destructive,
                                    confirm: "Disconnect Tailscale? If this app is connected over Tailscale it will lose the server.") {
                            try await form("/vpn/tailscale/disconnect")
                        }
                    } else {
                        AsyncButton(title: "Connect") { try await form("/vpn/tailscale/connect") }
                    }
                    Toggle("Offer as exit node", isOn: Binding(get: { ts["using_exit_node"].isTrue || st["exit_offered"].isTrue },
                                                               set: { v in model.run { try await form("/vpn/tailscale/exit-node", ["enabled": v ? "1" : "0"]) } }))
                    Spacer()
                    AsyncButton(title: "Log out of Tailscale", role: .destructive, confirm: "Log this server out of your tailnet?") {
                        try await form("/vpn/tailscale/logout")
                    }
                }
                if !ts["peers"].array.isEmpty {
                    DisclosureGroup("Tailnet devices (\(ts["peers"].array.count))") {
                        ForEach(Array(ts["peers"].array.enumerated()), id: \.offset) { _, p in
                            KV(p["hostname"].string ?? p["name"].text, "\(p["ip"].text) · \(p["online"].isTrue ? "online" : "offline")")
                        }
                    }
                }
            }
            Card(title: "WireGuard (backup way in)", icon: "lock.shield") {
                HStack {
                    Text(wg["enabled"].isTrue || wg["running"].isTrue ? "On" : "Off").font(.title3)
                    Spacer()
                    AsyncButton(title: wg["enabled"].isTrue || wg["running"].isTrue ? "Turn off" : "Turn on") {
                        try await form("/vpn/wireguard/toggle")
                    }
                }
                ForEach(Array(wg["peers"].array.enumerated()), id: \.offset) { _, p in
                    HStack {
                        Circle().fill(p["connected"].isTrue ? Color.green : Color.gray).frame(width: 8, height: 8)
                        Text(p["name"].text)
                        Text(p["ip"].text).foregroundStyle(.secondary)
                        Spacer()
                        Button("QR") { showQR(p["id"].text) }
                        Button("Config…") { saveConfig(p["id"].text, p["name"].text) }
                        AsyncButton(title: "Remove", role: .destructive, confirm: "Remove \(p["name"].text)?") {
                            try await form("/vpn/wireguard/peers/\(p["id"].text)/remove")
                        }
                    }
                }
                HStack {
                    TextField("New device name", text: $peerName)
                    AsyncButton(title: "Add device") {
                        try await form("/vpn/wireguard/peers", ["name": peerName])
                        peerName = ""
                    }
                    .disabled(peerName.isEmpty)
                }
                if let qr { Image(platformImage: qr).interpolation(.none).resizable().frame(width: 220, height: 220) }
                JSONTree(json: wg, label: "Reachability details")
            }
            FormAction(title: "Mount hints", icon: "externaldrive.connected.to.line.below", path: "/vpn/provider",
                       fields: [FormField(name: "provider", label: "Show addresses for",
                                          kind: .picker([("tailscale", "Tailscale"), ("wireguard", "WireGuard")]),
                                          initial: st["provider"].string ?? "tailscale")]) { await load() }
        }
        .task { await load() }
    }

    func load() async {
        do {
            st = try await model.api.request("GET", "/vpn/status")
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func form(_ path: String, _ body: [String: Any] = [:]) async throws {
        let j = try await model.api.request("POST", path, json: body)
        if let url = j["login_url"].string, let u = URL(string: url) { Platform.open(u) }
        model.flash(j["message"].string ?? "Done.", error: j["ok"].bool == false)
        await load()
    }

    func showQR(_ id: String) {
        model.run {
            qr = PlatformImage(data: try await model.api.data("/vpn/wireguard/peers/\(id)/qr.png"))
        }
    }

    func saveConfig(_ id: String, _ name: String) {
        model.run("Saved.") {
            try await Platform.save(name: "\(name).conf") { url in
                try await model.api.download("/vpn/wireguard/peers/\(id)/config", to: url)
            }
        }
    }
}

// MARK: - Backups

@MainActor
struct BackupsView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var status: JSON = .null
    @ViewState private var tm: JSON = .null
    @ViewState private var error: String?

    var body: some View {
        Page(title: "Backups", refresh: load) {
            ErrorLine(text: error)
            Card(title: "Time Machine", icon: "clock.arrow.circlepath") {
                let macs = tm["macs"].array + tm["items"].array
                if macs.isEmpty { JSONTree(json: tm, label: "Status") }
                ForEach(Array(macs.enumerated()), id: \.offset) { _, m in
                    KV(m["name"].string ?? m["mac"].text,
                       m["last_label"].string ?? m["last"].string ?? Fmt.ago(m["last_ts"].double),
                       color: levelColor(m["level"].text))
                }
            }
            Card(title: "Server backups", icon: "externaldrive.badge.timemachine") {
                JSONTree(json: status, label: "Jobs and latest snapshots")
                HStack {
                    AsyncButton(title: "Back up the panel database now", icon: "arrow.clockwise") {
                        let j = try await model.api.request("POST", "/backups/db/run", json: [:])
                        model.flash(j["message"].string ?? "Backed up.", error: j["ok"].bool == false)
                        await load()
                    }
                    Button("Export config…") { exportConfig() }
                    Button("Restore config…") { restore() }
                }
            }
        }
        .task { await load() }
    }

    func load() async {
        do {
            status = try await model.api.request("GET", "/backups/status")
            error = nil
        } catch { self.error = error.localizedDescription }
        tm = (try? await model.api.request("GET", "/backups/timemachine")) ?? tm
    }

    func exportConfig() {
        model.run("Saved.") {
            try await Platform.save(name: "homeserver-config.zip") { url in
                try await model.api.download("/backups/config/export", to: url)
            }
        }
    }

    func restore() {
        model.run {
            guard let url = await Platform.pickFiles(types: [.zip]).first,
                  let data = try? Data(contentsOf: url) else { return }
            guard await Platform.confirm("Restore \(url.lastPathComponent)?",
                                         "The server's settings are replaced with the ones in this backup.",
                                         button: "Restore") else { return }
            let j = try await model.api.request("POST", "/backups/config/restore",
                                                files: [FilePart(field: "backup_file", filename: url.lastPathComponent, data: data,
                                                                 mime: "application/zip")])
            model.flash(j["message"].string ?? "Restored.", error: j["ok"].bool == false)
        }
    }
}

// MARK: - System & settings

@MainActor
struct SystemView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var diag: JSON = .null
    @ViewState private var status: JSON = .null
    @ViewState private var running = false

    var checks: [JSON] { diag["checks"].array.isEmpty ? diag.array : diag["checks"].array }

    var body: some View {
        Page(title: "System & settings", refresh: load) {
            Card(title: "Power", icon: "power") {
                Text("Restarting the apps takes about a minute; a reboot a few. The app reconnects by itself.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    AsyncButton(title: "Restart the apps", icon: "arrow.triangle.2.circlepath",
                                confirm: "Restart every app on the server?") { try await power("restart-apps") }
                    AsyncButton(title: "Reboot", icon: "restart", role: .destructive,
                                confirm: "Reboot the server now?") { try await power("reboot") }
                    AsyncButton(title: "Shut down", icon: "power", role: .destructive,
                                confirm: "Shut the server down? You'll need to be there to turn it back on.") { try await power("shutdown") }
                }
            }
            Card(title: "Diagnostics", icon: "stethoscope",
                 trailing: AnyView(AsyncButton(title: running ? "Running…" : "Run checks") { await runDiag() })) {
                if checks.isEmpty { Text("Run the checks to see how everything is doing.").foregroundStyle(.secondary) }
                ForEach(Array(checks.enumerated()), id: \.offset) { _, c in
                    HStack(alignment: .top) {
                        Image(systemName: c["ok"].isTrue ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(c["ok"].isTrue ? Color.green : Color.orange)
                        VStack(alignment: .leading) {
                            Text(c["label"].text)
                            Text(c["detail"].text).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let fix = c["fix"].string, !fix.isEmpty {
                            AsyncButton(title: "Fix") {
                                diag = try await model.api.request("POST", "/system/diagnostics/fix", json: ["fix": fix])
                                model.flash(diag["message"].string ?? "Done.", error: diag["ok"].bool == false)
                            }
                        }
                    }
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 16, alignment: .top)], spacing: 16) {
                FormAction(title: "Time", icon: "clock", path: "/settings/time",
                           fields: [FormField(name: "timezone", label: "Time zone (e.g. America/New_York)")],
                           fixed: ["action": "set_timezone"], submit: "Set time zone")
                FormAction(title: "Network time (NTP)", icon: "antenna.radiowaves.left.and.right", path: "/settings/time",
                           fields: [FormField(name: "ntp_enabled", label: "Keep the clock in sync", kind: .toggle, initial: "1")],
                           fixed: ["action": "toggle_ntp"])
                FormAction(title: "SMB share password", icon: "externaldrive.connected.to.line.below", path: "/settings/samba-password",
                           fields: [FormField(name: "smb_password", label: "New password", kind: .secret)], submit: "Set")
                Card(title: "Push notifications", icon: "bell.badge") {
                    Text("Moved to their own section: what the server sends to this \(Platform.noun), quiet hours, and a test button.")
                        .foregroundStyle(.secondary)
                    Button("Open Notifications") { model.selection = .notifications }
                }
                FormAction(title: "Daily summary", icon: "envelope", path: "/settings/daily-summary",
                           fields: [FormField(name: "enabled", label: "Send a daily summary", kind: .toggle),
                                    FormField(name: "hour", label: "Hour (0–23)", initial: "8")])
                FormAction(title: "Dynamic DNS", icon: "globe", path: "/settings/ddns",
                           fields: [FormField(name: "enabled", label: "On", kind: .toggle),
                                    FormField(name: "provider", label: "Provider", initial: "cloudflare"),
                                    FormField(name: "domain", label: "Domain"),
                                    FormField(name: "zone_id", label: "Zone id"),
                                    FormField(name: "record_id", label: "Record id"),
                                    FormField(name: "token", label: "API token", kind: .secret),
                                    FormField(name: "interval_minutes", label: "Every (minutes)", initial: "10")])
                FormAction(title: "Phone inbox key", icon: "iphone.and.arrow.forward", note: "For the iPhone Shortcut that sends files to the server.",
                           path: "/settings/inbox-keys", fields: [FormField(name: "name", label: "Device name", initial: "iPhone")],
                           submit: "Create key")
                FormAction(title: "Revoke a phone inbox key", icon: "iphone.slash", path: "/settings/inbox-keys/revoke",
                           fields: [FormField(name: "id", label: "Key id")], submit: "Revoke", destructive: true)
                FormAction(title: "Widget key", icon: "rectangle.3.group", path: "/settings/widget-key",
                           fields: [FormField(name: "action", label: "Action", kind: .picker([("new", "Create a new key"), ("revoke", "Revoke")]),
                                              initial: "new")], submit: "Go")
                FormAction(title: "Host service", icon: "gearshape", path: "/settings/gateway-service/restart",
                           fields: [FormField(name: "service", label: "Service name")], submit: "Restart")
            }
            if !status.isNull { JSONTree(json: status, label: "Everything the server reports (status document)") }
        }
        .task { await load() }
    }

    func load() async {
        status = (try? await model.api.request("GET", "/system/status")) ?? status
    }

    func runDiag() async {
        running = true
        defer { running = false }
        do { diag = try await model.api.request("GET", "/system/diagnostics") } catch {
            model.flash(error.localizedDescription, error: true)
        }
    }

    func power(_ action: String) async throws {
        let j = try await model.api.request("POST", "/system/power", json: ["action": action])
        model.flash(j["message"].string ?? "OK.", error: j["ok"].bool == false)
    }
}
