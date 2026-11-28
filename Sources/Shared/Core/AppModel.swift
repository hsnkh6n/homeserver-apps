import Foundation
import Observation
import SwiftUI

enum Pane: String, CaseIterable, Identifiable, Hashable {
    case dashboard, stats, files, cloud, downloads, room, notifications, dns, network, vpn, security, accounts, backups, system, account
    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .stats: return "Stats"
        case .files: return "Files"
        case .cloud: return "Cloud folder"
        case .notifications: return "Notifications"
        case .downloads: return "Downloads"
        case .room: return "Dorm room"
        case .dns: return "Ad blocking & DNS"
        case .network: return "Network"
        case .vpn: return "VPN"
        case .security: return "Security"
        case .accounts: return "Accounts"
        case .backups: return "Backups"
        case .system: return "System & settings"
        case .account: return "My account"
        }
    }

    var icon: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.67percent"
        case .stats: return "chart.xyaxis.line"
        case .files: return "externaldrive"
        case .cloud: return "icloud"
        case .notifications: return "bell.badge"
        case .downloads: return "arrow.down.circle"
        case .room: return "lightbulb"
        case .dns: return "shield.lefthalf.filled"
        case .network: return "point.3.connected.trianglepath.dotted"
        case .vpn: return "lock.shield"
        case .security: return "checkmark.shield"
        case .accounts: return "person.2"
        case .backups: return "clock.arrow.circlepath"
        case .system: return "gearshape.2"
        case .account: return "person.crop.circle"
        }
    }

    /// The per-account service that unlocks it (accounts.SERVICES), or nil
    /// for always-there sections; admin-only sections say so.
    var service: String? {
        switch self {
        case .stats: return "stats"
        case .files, .cloud: return "storage"
        case .downloads: return "downloads"
        case .room: return "room"
        default: return nil
        }
    }

    var adminOnly: Bool { [.notifications, .dns, .network, .vpn, .security, .accounts, .backups, .system].contains(self) }

    var group: String {
        switch self {
        case .dashboard, .stats: return "Overview"
        case .files, .cloud, .downloads: return "Storage"
        case .room: return "Home"
        case .notifications, .dns, .network, .vpn, .security, .accounts, .backups, .system: return "Admin"
        case .account: return "You"
        }
    }
}

@MainActor
@Observable
final class AppModel {
    var profile: ServerProfile
    let api: APIClient
    var paired: Bool
    var me: JSON = .null
    var route: Route?
    var connectionError: String?
    var selection: Pane? = .dashboard
    var banner: String?
    var approvalPrompt = false
    var toast: Toast?

    struct Toast: Equatable { let text: String; let error: Bool; let id = UUID() }

    /// A short message at the bottom of the window.
    func flash(_ text: String, error: Bool = false) {
        let t = Toast(text: text, error: error)
        toast = t
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(error ? 6 : 3))
            if self.toast == t { self.toast = nil }
        }
    }

    /// Run an action from a button: errors become a red toast.
    func run(_ okText: String? = nil, _ work: @escaping () async throws -> Void) {
        Task { @MainActor in
            do {
                try await work()
                if let okText { flash(okText) }
            } catch is UserCancelled {
                // closed a save/open dialog: nothing to say
            } catch {
                flash(error.localizedDescription, error: true)
            }
        }
    }
    private var approvalContinuation: CheckedContinuation<(password: String, totp: String)?, Never>?

    let cloud = CloudSync()
    let notifier = Notifier()
    let connection = ConnectionManager()
    @ObservationIgnored private var backgroundStarted = false

    init() {
        let p = ServerProfile.load()
        profile = p
        api = APIClient(profile: p)
        paired = api.isPaired
        api.onSignedOut = { [weak self] msg in
            self?.paired = false
            self?.me = .null
            self?.banner = msg
            self?.cloud.stop()
        }
        notifier.onOpen = { [weak self] pane in self?.selection = pane }
        api.onRoute = { [weak self] r in self?.route = r }
        api.askAdminApproval = { [weak self] in
            guard let self else { return nil }
            return await withCheckedContinuation { cont in
                self.approvalContinuation = cont
                self.approvalPrompt = true
            }
        }
        if paired { connection.start(api: api) }
    }

    var online: Bool { connection.state == .online }

    var role: String { me["role"].text }
    var isAdmin: Bool { role == "admin" }
    var username: String { me["user"]["username"].text }
    var access: Set<String> { Set(me["user"]["access"].array.map(\.text)) }
    var outside: Bool { route == .publicPortal }

    func visible(_ s: Pane) -> Bool {
        if me.isNull { return s == .dashboard || s == .account }
        if isAdmin { return true }
        if s.adminOnly { return false }
        if let svc = s.service { return access.contains(svc) }
        return true
    }

    func saveProfile(_ p: ServerProfile) {
        profile = p
        p.save()
        api.profile = p
        api.forgetRoute()
        connection.retryNow()
    }

    func load() async {
        guard paired else { return }
        do {
            me = try await api.request("GET", "/me")
            connectionError = nil
            startBackground()
            // Back after a drop or sleep: catch up right away.
            if cloud.config.enabled { cloud.syncNow() }
            if isAdmin { Task { await notifier.check(api) } }
        } catch let e as AppError {
            if case .signedOut = e { return }
            connectionError = e.localizedDescription
        } catch {
            connectionError = error.localizedDescription
        }
    }

    /// The Cloud folder and push notifications keep running while the app
    /// is open (menu bar included), window or not.
    func startBackground() {
        guard paired, !backgroundStarted else { return }
        backgroundStarted = true
        notifier.start(model: self)
        if cloud.config.enabled { cloud.start(api: api) }
    }

    func pair(username: String, password: String, totp: String, deviceName: String) async throws {
        let j = try await api.enroll(username: username, password: password, totp: totp, deviceName: deviceName)
        paired = true
        connection.start(api: api)
        banner = j["outside"].isTrue ? "Paired over the public portal." : nil
        await load()
    }

    @ObservationIgnored private let webSignIn = WebSignIn()

    func pairWithPasskey(deviceName: String) async throws {
        let j = try await api.enrollWithPasskey(deviceName: deviceName, signIn: webSignIn)
        paired = true
        connection.start(api: api)
        banner = j["outside"].isTrue ? "Paired over the public portal." : nil
        await load()
    }

    func signOut() async {
        cloud.reset()
        notifier.stop()
        backgroundStarted = false
        await api.unpair(tellServer: true)
        paired = false
        me = .null
    }

    func answerApproval(_ value: (password: String, totp: String)?) {
        approvalPrompt = false
        approvalContinuation?.resume(returning: value)
        approvalContinuation = nil
    }
}
