import SwiftUI

@MainActor
struct RootView: View {
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.paired {
                MainView()
            } else {
                PairingView()
            }
        }
        .sheet(isPresented: Binding(get: { model.approvalPrompt }, set: { if !$0 { model.answerApproval(nil) } })) {
            AdminApprovalSheet()
        }
    }
}

@MainActor
struct MainView: View {
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        @ViewBindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(["Overview", "Storage", "Home", "Admin", "You"], id: \.self) { group in
                    let items = Pane.allCases.filter { $0.group == group && model.visible($0) }
                    if !items.isEmpty {
                        Section(group) {
                            ForEach(items) { s in
                                Label(s.title, systemImage: s.icon).tag(s)
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
            .safeAreaInset(edge: .bottom) { ConnectionBadge().padding(10).background(.bar) }
            #if os(iOS)
            .navigationTitle("Home Server")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { ConnectionSettingsLink(title: "Settings") } }
            #endif
        } detail: {
            VStack(spacing: 0) {
                if let b = model.banner {
                    HStack {
                        Image(systemName: "info.circle")
                        Text(b)
                        Spacer()
                        Button("Dismiss") { model.banner = nil }.buttonStyle(.borderless)
                    }
                    .padding(8)
                    .background(.yellow.opacity(0.15))
                }
                if !model.online && !model.me.isNull { OfflineBar() }
                if model.me.isNull && (!model.online || model.connectionError != nil) {
                    Reconnecting()
                } else {
                    detail(model.selection ?? .dashboard)
                        .id(model.connection.generation)          // reload when the connection comes back
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let t = model.toast {
                Label(t.text, systemImage: t.error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(t.error ? Color.red.opacity(0.5) : Color.green.opacity(0.4)))
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { model.toast = nil }
            }
        }
        .animation(.spring(duration: 0.3), value: model.toast)
        .task(id: model.connection.generation) { await model.load() }
    }

    @ViewBuilder
    func detail(_ s: Pane) -> some View {
        switch s {
        case .dashboard: DashboardView()
        case .stats: StatsView()
        case .files: FilesView()
        case .cloud: CloudView()
        case .notifications: NotificationsView()
        case .downloads: DownloadsView()
        case .room: RoomView()
        case .dns: DNSView()
        case .network: NetworkView()
        case .vpn: VPNView()
        case .security: SecurityView()
        case .accounts: AccountsView()
        case .backups: BackupsView()
        case .system: SystemView()
        case .account: MyAccountView()
        }
    }
}

@MainActor
struct ConnectionBadge: View {
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        let c = model.connection
        HStack(spacing: 6) {
            Circle().fill(dot(c.state)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title(c.state)).font(.caption.weight(.semibold))
                Text(model.username.isEmpty ? model.profile.mode.short : "\(model.username) · \(model.role)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if c.state != .online {
                Button { c.retryNow() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Try now")
            }
        }
        .help(help(c.state))
    }

    func dot(_ s: ConnectionManager.State) -> Color {
        switch s {
        case .online: return .green
        case .connecting: return .yellow
        case .offline: return .red
        }
    }

    func title(_ s: ConnectionManager.State) -> String {
        switch s {
        case .online:
            let ms = model.api.latencyMs.map { " · \($0) ms" } ?? ""
            return (model.route?.rawValue ?? "Connected") + ms
        case .connecting: return "Connecting…"
        case .offline: return "Offline — retrying"
        }
    }

    func help(_ s: ConnectionManager.State) -> String {
        if case .offline(let why) = s { return why }
        return "The app picks the best way to your server by itself: the backup cable, then Tailscale, then the public portal."
    }
}

/// A slim bar while the connection is down but the last screen is still shown.
@MainActor
struct OfflineBar: View {
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        let c = model.connection
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            if case .offline(let why) = c.state {
                Text("Reconnecting — \(why)").lineLimit(1)
            } else {
                Text("Reconnecting…")
            }
            Spacer()
            if let d = c.nextRetry, d > Date() {
                Text(d, style: .timer).monospacedDigit().foregroundStyle(.secondary)
            }
            Button("Try now") { c.retryNow() }.buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.orange.opacity(0.15))
    }
}

/// Instead of a dead end: what's happening, and that it keeps trying.
@MainActor
struct Reconnecting: View {
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        let c = model.connection
        ContentUnavailableView {
            Label(c.state == .connecting ? "Connecting to your server…" : "Can't reach your server yet",
                  systemImage: c.state == .connecting ? "antenna.radiowaves.left.and.right" : "wifi.exclamationmark")
        } description: {
            VStack(spacing: 6) {
                if case .offline(let why) = c.state { Text(why) }
                else if let err = model.connectionError, c.state == .online { Text(err) }
                Text("The app keeps trying by itself — Tailscale, then the public portal — and reconnects the moment one answers.")
                    .foregroundStyle(.secondary)
                if let d = c.nextRetry, d > Date() {
                    HStack(spacing: 4) { Text("Next try in"); Text(d, style: .timer).monospacedDigit() }
                        .foregroundStyle(.secondary)
                }
                if model.profile.mode != .automatic {
                    Text("Connection is set to “\(model.profile.mode.short)” only, so the app can't fall back to another way in.")
                        .foregroundStyle(.orange)
                    Button("Use Automatic") {
                        var p = model.profile
                        p.mode = .automatic
                        model.saveProfile(p)
                    }
                }
            }
        } actions: {
            Button("Try now") {
                c.retryNow()
                Task { await model.load() }
            }
            ConnectionSettingsLink()
        }
    }
}

@MainActor
struct AdminApprovalSheet: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var password = ""
    @ViewState private var totp = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Admin approval needed").font(.title3.bold())
            Text("From outside the house, deleting files or changing passkeys needs the admin password, typed in here. It's valid for 5 minutes.")
                .foregroundStyle(.secondary)
            SecureField("Admin password", text: $password)
            TextField("6-digit code (if 2FA is on)", text: $totp)
            HStack {
                Spacer()
                Button("Cancel") { model.answerApproval(nil) }.keyboardShortcut(.cancelAction)
                Button("Approve") { model.answerApproval((password, totp)) }
                    .keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .padding(20)
        .macFrame(width: 420)
    }
}
