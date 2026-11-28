import SwiftUI

@MainActor
struct MyAccountView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var apps: JSON = .null

    var body: some View {
        let me = model.me
        Page(title: "My account", refresh: load) {
            Card(title: me["user"]["username"].string ?? "—", icon: "person.crop.circle") {
                KV("Role", me["role"].text)
                KV("Signed in with", me["login_method"].text)
                KV("Connected via", model.route?.rawValue ?? "—")
                KV("Keys", DeviceKeys.kind == .secureEnclave ? "Secure Enclave (can't be copied off this \(Platform.noun))"
                       : "Software keys in the keychain (this \(Platform.noun) has no Secure Enclave)",
                   color: DeviceKeys.kind == .secureEnclave ? .green : .orange)
                if (me["reauth_until"].double ?? 0) > Date().timeIntervalSince1970 {
                    KV("Confirmed until", Fmt.date(me["reauth_until"].double))
                }
                if !me["user"]["builtin"].isTrue {
                    KV("Access", me["user"]["access"].array.map(\.text).joined(separator: ", "))
                }
                HStack {
                    AsyncButton(title: "Confirm it's me (\(Platform.biometry))", icon: "touchid") {
                        try await model.api.confirmWithTouchID(reason: "test \(Platform.biometry) with your home server")
                        model.flash("Confirmed for 5 minutes.")
                        await model.load()
                    }
                    Spacer()
                    AsyncButton(title: "Sign out of this \(Platform.noun)", icon: "rectangle.portrait.and.arrow.right", role: .destructive,
                                confirm: "Sign out? This \(Platform.noun)'s key is deleted and you'll have to pair again.") {
                        await model.signOut()
                    }
                }
            }
            Card(title: "Passkeys (for the web panel)", icon: "person.badge.key") {
                if me["passkeys"].array.isEmpty { Text("No passkeys. Add them from the web panel in Safari.").foregroundStyle(.secondary) }
                ForEach(Array(me["passkeys"].array.enumerated()), id: \.offset) { _, p in
                    HStack {
                        Text(p["name"].text)
                        Text(p["rp_id"].text).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("used \(Fmt.ago(p["last_used"].double))").font(.caption).foregroundStyle(.secondary)
                        AsyncButton(title: "Remove", role: .destructive, confirm: "Remove the passkey \(p["name"].text)?") {
                            try await model.api.request("DELETE", "/passkeys/\(p["id"].text)")
                            await model.load()
                        }
                    }
                }
            }
            Card(title: "My paired apps", icon: "macbook.and.iphone") {
                AppDevicesList(devices: apps["devices"].array.filter { model.isAdmin ? $0["username"].text == model.username : true }) {
                    await load()
                }
            }
        }
        .task { await load() }
    }

    func load() async {
        await model.load()
        apps = (try? await model.api.request("GET", "/apps/devices")) ?? apps
    }
}

/// The app's own settings (⌘,): where the server is and how to reach it.
@MainActor
struct AppSettingsView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var p = ServerProfile()
    @ViewState private var result: String?
    @ViewState private var pins: [String: String] = [:]

    var body: some View {
        Form {
            Section("Connection") {
                Picker("Connect using", selection: $p.mode) {
                    ForEach(ConnectionMode.allCases) { Text($0.label).tag($0) }
                }
                TextField("Tailscale", text: $p.tailscaleURL)
                TextField("Public portal", text: $p.publicURL)
                TextField("Backup cable / LAN", text: $p.cableURL)
                HStack {
                    Button("Save and test") {
                        model.saveProfile(p)
                        Task {
                            do {
                                _ = try await model.api.resolve(force: true)
                                result = "Connected via \(model.api.route?.rawValue ?? "?")."
                                await model.load()
                            } catch { result = error.localizedDescription }
                            refreshPins()
                        }
                    }
                    if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section("Self-signed certificates") {
                Text("The backup-cable address uses the server's own certificate. Approve it once here after checking its fingerprint (on the server: make cert-fingerprint, or openssl x509 -fingerprint -sha256).")
                    .font(.caption).foregroundStyle(.secondary)
                if let host = URL(string: p.cableURL)?.host, let fp = TrustStore.shared.refused(host: host) {
                    VStack(alignment: .leading) {
                        Text("\(host) offered:").font(.caption)
                        Text(fp).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        Button("Trust this certificate for \(host)") {
                            TrustStore.shared.pin(host: host, sha256: fp)
                            refreshPins()
                        }
                    }
                }
                ForEach(pins.keys.sorted(), id: \.self) { h in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(h)
                            Text(pins[h] ?? "").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget") { TrustStore.shared.unpin(host: h); refreshPins() }
                    }
                }
            }
            Section("This \(Platform.noun)") {
                LabeledContent("Paired", value: model.paired ? "yes" : "no")
                LabeledContent("Keys", value: DeviceKeys.kind == .secureEnclave ? "Secure Enclave" : DeviceKeys.kind == .software ? "Software" : "—")
                if model.paired {
                    Button("Sign out and forget this \(Platform.noun)'s key", role: .destructive) { Task { await model.signOut() } }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { p = model.profile; refreshPins() }
    }

    func refreshPins() { pins = TrustStore.shared.pins }
}
