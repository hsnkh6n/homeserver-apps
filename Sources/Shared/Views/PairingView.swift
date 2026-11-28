import SwiftUI

/// First run: where the server is, then sign in once (passkey or password)
/// to pair this Mac / iPhone.
@MainActor
struct PairingView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var profile = ServerProfile()
    @ViewState private var username = ""
    @ViewState private var password = ""
    @ViewState private var totp = ""
    @ViewState private var needsCode = false
    @ViewState private var deviceName = Platform.deviceName
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var probe: String?
    @ViewState private var showPassword = false

    var body: some View {
        #if os(macOS)
        macBody
        #else
        phoneBody
        #endif
    }

    var passkeyButton: some View {
        Button { Task { await pairWithPasskey() } } label: {
            Label("Sign in with a passkey", systemImage: "person.badge.key.fill")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(busy)
    }

    var passkeyNote: String {
        "Opens your server's sign-in page in a secure browser window. Use the passkey saved in iCloud Keychain "
            + "(or your password and code), then approve this \(Platform.noun). Your password is never given to the app."
    }

    #if os(iOS)
    var phoneBody: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Image(systemName: "server.rack").font(.system(size: 34)).foregroundStyle(.tint)
                        Text("Connect to your home server").font(.title2.bold())
                        Text("Sign in once. This \(Platform.noun) then gets its own key, kept in the Secure Enclave.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Picker("Connect using", selection: $profile.mode) {
                        ForEach(ConnectionMode.allCases) { Text($0.label).tag($0) }
                    }
                    TextField("Tailscale address", text: $profile.tailscaleURL, prompt: Text("https://bubly.<tailnet>.ts.net"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Public web portal", text: $profile.publicURL, prompt: Text("https://hsnk-server.com"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Backup cable / LAN", text: $profile.cableURL, prompt: Text("https://10.77.77.1"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Test connection") { Task { await test() } }
                    if let probe { Text(probe).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Where is the server?") }
                Section {
                    TextField("Name this \(Platform.noun)", text: $deviceName)
                    passkeyButton.listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                } header: { Text("Sign in") } footer: { Text(passkeyNote) }
                Section {
                    DisclosureGroup("Use username and password instead", isExpanded: $showPassword) {
                        TextField("Username", text: $username)
                            .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password).textContentType(.password)
                        if needsCode {
                            TextField("6-digit code", text: $totp).keyboardType(.numberPad).textContentType(.oneTimeCode)
                        }
                        Button("Pair this \(Platform.noun)") { Task { await pair() } }
                            .disabled(busy || username.isEmpty || password.isEmpty)
                    }
                } footer: {
                    Text("From outside, the admin account signs in with its passkey only. User accounts with “Sign in from outside” can use either.")
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
                if let b = model.banner {
                    Section { Label(b, systemImage: "info.circle").foregroundStyle(.secondary) }
                }
            }
            .overlay { if busy { ProgressView().controlSize(.large) } }
            .navigationTitle("Home Server")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear { profile = model.profile }
    }
    #endif

    #if os(macOS)
    var macBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    Image(systemName: "server.rack").font(.system(size: 40)).foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        Text("Connect to your home server").font(.largeTitle.bold())
                        Text("Sign in once. This \(Platform.noun) then gets its own key, kept in the Secure Enclave — your password isn't stored.")
                            .foregroundStyle(.secondary)
                    }
                }

                GroupBox("Where is the server?") {
                    Form {
                        Picker("Connect using", selection: $profile.mode) {
                            ForEach(ConnectionMode.allCases) { Text($0.label).tag($0) }
                        }
                        TextField("Tailscale address", text: $profile.tailscaleURL, prompt: Text("https://bubly.<tailnet>.ts.net"))
                        TextField("Public web portal", text: $profile.publicURL, prompt: Text("https://hsnk-server.com"))
                        TextField("Backup cable / LAN", text: $profile.cableURL, prompt: Text("https://10.77.77.1"))
                        HStack {
                            Button("Test connection") { Task { await test() } }
                            if let probe { Text(probe).font(.callout).foregroundStyle(.secondary) }
                        }
                    }
                    .formStyle(.grouped)
                }

                GroupBox("Sign in") {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Name this \(Platform.noun)", text: $deviceName)
                        passkeyButton
                        Text(passkeyNote).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(8)
                }

                GroupBox {
                    Form {
                        TextField("Username", text: $username).textContentType(.username)
                        SecureField("Password", text: $password).textContentType(.password)
                        if needsCode {
                            TextField("6-digit code from your authenticator", text: $totp)
                        }
                    }
                    .formStyle(.grouped)
                    Text("From outside, the admin account signs in with its passkey only. User accounts with “Sign in from outside” can use either.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
                } label: { Text("Or with username and password") }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                if let b = model.banner {
                    Label(b, systemImage: "info.circle").foregroundStyle(.secondary)
                }

                HStack {
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Pair with password") { Task { await pair() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || username.isEmpty || password.isEmpty)
                }
            }
            .padding(28)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .onAppear { profile = model.profile }
    }
    #endif

    func pairWithPasskey() async {
        busy = true
        error = nil
        defer { busy = false }
        model.saveProfile(profile)
        do {
            try await model.pairWithPasskey(deviceName: deviceName)
        } catch is UserCancelled {
            // closed the sheet
        } catch {
            self.error = error.localizedDescription
        }
    }

    func test() async {
        model.saveProfile(profile)
        probe = "Trying…"
        do {
            _ = try await model.api.resolve(force: true)
            probe = "Reached it via \(model.api.route?.rawValue ?? "?")."
        } catch {
            probe = error.localizedDescription
        }
    }

    func pair() async {
        busy = true
        error = nil
        defer { busy = false }
        model.saveProfile(profile)
        do {
            try await model.pair(username: username, password: password, totp: totp, deviceName: deviceName)
            password = ""
            totp = ""
        } catch let e as AppError {
            if e.code == "totp_required" || e.code == "bad_totp" { needsCode = true }
            error = e.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
}
