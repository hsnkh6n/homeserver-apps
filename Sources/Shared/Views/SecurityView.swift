import SwiftUI

@MainActor
struct SecurityView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var sessions: JSON = .null
    @ViewState private var apps: JSON = .null
    @ViewState private var audit: JSON = .null
    @ViewState private var scan: JSON = .null
    @ViewState private var pub: JSON = .null
    @ViewState private var q = ""
    @ViewState private var qr: PlatformImage?

    var body: some View {
        Page(title: "Security", refresh: load) {
            Card(title: "Paired apps", icon: "macbook.and.iphone") {
                Text("Each app has its own key in its device's Secure Enclave. Tokens last \(Int((apps["token_seconds"].double ?? 900) / 60)) minutes; an app unused for \(apps["idle_days"].text) days is signed out.")
                    .font(.caption).foregroundStyle(.secondary)
                AppDevicesList(devices: apps["devices"].array, showUser: true) { await load() }
            }
            Card(title: "Signed-in sessions", icon: "person.badge.key",
                 trailing: AnyView(AsyncButton(title: "Sign out all others", role: .destructive,
                                               confirm: "Sign out every other browser and app?") {
                     try await post("/security/sessions/revoke", ["id": "others"])
                 })) {
                ForEach(Array(sessions["sessions"].array.enumerated()), id: \.offset) { _, s in
                    HStack(alignment: .top) {
                        Image(systemName: s["method"].text.hasPrefix("app") ? "macbook" : "safari")
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(s["device"].text).font(.body.weight(.medium))
                                if s["current"].isTrue { Pill(text: "this", color: .green) }
                            }
                            Text("\(s["method"].text) · \(s["ip"].text) · signed in \(s["signed_in_label"].text) · seen \(s["last_seen_label"].text)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        AsyncButton(title: "Sign out", role: .destructive) { try await post("/security/sessions/revoke", ["id": s["id"].text]) }
                    }
                }
                if !sessions["trusted"].array.isEmpty {
                    Divider()
                    Text("Browsers that skip the 2FA code").font(.subheadline.weight(.semibold))
                    ForEach(Array(sessions["trusted"].array.enumerated()), id: \.offset) { _, t in
                        HStack {
                            Text(t["device"].string ?? t["ua"].text).lineLimit(1)
                            Spacer()
                            AsyncButton(title: "Forget") { try await post("/security/trusted/revoke", ["id": t["id"].text]) }
                        }
                    }
                }
            }
            HStack(alignment: .top, spacing: 16) {
                Card(title: "Night scan", icon: "moon.stars") {
                    if scan["installed"].bool == false {
                        Text("Not installed yet (make scan-install on the server).").foregroundStyle(.secondary)
                    } else {
                        KV("Last run", scan["last_label"].string ?? scan["finished"].string ?? Fmt.ago(scan["ts"].double))
                        KV("Result", scan["summary"].string ?? scan["status"].string ?? "—", color: levelColor(scan["level"].text))
                        JSONTree(json: scan, label: "Full report")
                    }
                }
                Card(title: "Public address", icon: "globe") {
                    KV("Address", pub["hostname"].string ?? "—")
                    KV("Admin from outside", pub["admin_mode"].text == "block" ? "blocked" : "passkey only")
                    KV("User sign-in", pub["standard_login"].isTrue ? "allowed" : "off")
                    KV("User sessions", "\(pub["session_days"].text) days")
                    if (pub["enroll_until"].double ?? 0) > Date().timeIntervalSince1970 {
                        Text("Passkey setup window open until \(Fmt.date(pub["enroll_until"].double)).").foregroundStyle(.orange)
                    }
                    if !model.outside {
                        AsyncButton(title: "Open 10-minute passkey setup window") {
                            try await post("/security/public-access/passkey-window", [:])
                        }
                    }
                }
            }
            Card(title: "Admin password and two-factor sign-in", icon: "key") {
                FormAction(title: "Change the admin password", icon: "key.fill",
                           note: "Signs out every browser and app, this one included — pair again afterwards.",
                           path: "/security/admin-password",
                           fields: [FormField(name: "current_password", label: "Current password", kind: .secret),
                                    FormField(name: "new_password", label: "New password (12+ characters)", kind: .secret),
                                    FormField(name: "confirm_password", label: "New password again", kind: .secret)],
                           submit: "Change password", confirm: "Change the admin password and sign out everywhere?")
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading) {
                        FormAction(title: "Set up 2FA", icon: "qrcode", note: "Step 1: get the code for your authenticator app.",
                                   path: "/security/2fa/enroll", fields: [], submit: "Start setup") {
                            qr = PlatformImage(data: (try? await model.api.data("/security/2fa/qr.png")) ?? Data())
                        }
                        if let qr { Image(platformImage: qr).interpolation(.none).resizable().frame(width: 200, height: 200) }
                        FormAction(title: "Finish 2FA setup", icon: "checkmark.shield", path: "/security/2fa/confirm",
                                   fields: [FormField(name: "code", label: "6-digit code")], submit: "Turn on 2FA")
                    }
                    FormAction(title: "Turn 2FA off", icon: "xmark.shield", path: "/security/2fa/disable",
                               fields: [FormField(name: "password", label: "Admin password", kind: .secret)],
                               submit: "Turn off", destructive: true)
                }
            }
            Card(title: "Audit log", icon: "list.bullet.rectangle",
                 trailing: AnyView(Button("Export CSV…") { exportAudit() })) {
                HStack {
                    TextField("Search", text: $q).onSubmit { Task { await loadAudit() } }
                    Button("Search") { Task { await loadAudit() } }
                }
                ForEach(Array(audit["rows"].array.prefix(200).enumerated()), id: \.offset) { _, r in
                    HStack(alignment: .top) {
                        Text(r["time"].string ?? r["ts"].string ?? "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .leading)
                        Text(r["event"].string ?? r["kind"].text).font(.caption.weight(.semibold)).frame(width: 140, alignment: .leading)
                        Text(r["detail"].string ?? r["message"].text).font(.caption).textSelection(.enabled)
                        Spacer()
                    }
                }
            }
            AsyncButton(title: "Sign out everywhere", icon: "rectangle.portrait.and.arrow.right", role: .destructive,
                        confirm: "Sign out every browser and app, including this one?") {
                try await post("/security/signout-all", [:])
            }
        }
        .task { await load() }
    }

    func load() async {
        sessions = (try? await model.api.request("GET", "/security/sessions")) ?? sessions
        apps = (try? await model.api.request("GET", "/apps/devices")) ?? apps
        scan = (try? await model.api.request("GET", "/security/nightscan")) ?? scan
        pub = (try? await model.api.request("GET", "/security/public-access")) ?? pub
        await loadAudit()
    }

    func loadAudit() async {
        audit = (try? await model.api.request("GET", "/security/audit", query: ["q": q, "limit": "200"])) ?? audit
    }

    func post(_ path: String, _ body: [String: Any]) async throws {
        let j = try await model.api.request("POST", path, json: body)
        model.flash(j["message"].string ?? "Done.", error: j["ok"].bool == false)
        await load()
    }

    func exportAudit() {
        model.run("Saved.") {
            try await Platform.save(name: "audit-log.csv") { url in
                try await model.api.download("/security/audit/export.csv", query: ["q": q], to: url)
            }
        }
    }
}

@MainActor
struct AppDevicesList: View {
    var devices: [JSON]
    var showUser = false
    var reload: () async -> Void
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        if devices.isEmpty { Text("No paired apps.").foregroundStyle(.secondary) }
        ForEach(Array(devices.enumerated()), id: \.offset) { _, d in
            HStack {
                Image(systemName: d["platform"].text.lowercased().contains("ios") ? "iphone" : "laptopcomputer")
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(d["name"].text).font(.body.weight(.medium))
                        if d["current"].isTrue { Pill(text: "this \(Platform.noun)", color: .green) }
                        if showUser { Pill(text: d["username"].text) }
                    }
                    Text("paired \(Fmt.date(d["created_at"].double)) · last used \(Fmt.ago(d["last_seen"].double)) from \(d["last_ip"].text)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                AsyncButton(title: "Remove", role: .destructive, confirm: "Remove \(d["name"].text)? It will have to be paired again.") {
                    try await model.api.request("POST", "/apps/devices/\(d["id"].text)/revoke", json: [:])
                    if d["current"].isTrue {
                        await model.signOut()
                    } else {
                        model.flash("Removed.")
                        await reload()
                    }
                }
            }
        }
    }
}
