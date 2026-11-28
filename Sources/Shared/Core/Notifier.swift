import Foundation
import Observation
import UserNotifications

/// Push notifications from the server (push.py), shown as system
/// notifications. The app asks the server every 20 seconds for anything
/// newer than the last one it showed; nothing goes through Apple's or anyone
/// else's push service. Keeps running in the menu bar when the window is
/// closed.
@MainActor
@Observable
final class Notifier {
    var permission = "unknown"          // allowed · denied · not asked · unavailable
    var lastCheck: Date?
    var lastError: String?
    var shown = 0
    var storedEnabledHere: Bool = UserDefaults.standard.object(forKey: "push.here") as? Bool ?? true
    var enabledHere: Bool {
        get { storedEnabledHere }
        set { storedEnabledHere = newValue; UserDefaults.standard.set(newValue, forKey: "push.here") }
    }

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored var onOpen: ((Pane) -> Void)? {
        didSet { delegate.onOpen = onOpen }
    }
    @ObservationIgnored private let delegate = NotificationDelegate()

    /// UNUserNotificationCenter needs a real app bundle; `swift run` has none.
    var available: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }

    private func cursorKey(_ api: APIClient) -> String { "push.cursor.\(api.deviceID ?? "none")" }

    func start(model: AppModel) {
        guard loop == nil else { return }
        if available {
            let c = UNUserNotificationCenter.current()
            c.delegate = delegate
            c.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                Task { @MainActor in self.permission = granted ? "allowed" : "denied" }
            }
        } else {
            permission = "unavailable"
        }
        loop = Task { @MainActor [weak self, weak model] in
            while let self, let model, !Task.isCancelled {
                if model.paired && model.isAdmin && self.enabledHere {
                    await self.check(model.api)
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func check(_ api: APIClient) async {
        let key = cursorKey(api)
        let since = UserDefaults.standard.object(forKey: key) as? Int
        do {
            var q: [String: String] = [:]
            if let since { q["since"] = String(since) }
            let j = try await api.request("GET", "/notifications/push", query: q)
            for item in j["items"].array { show(item) }
            if let c = j["cursor"].int { UserDefaults.standard.set(c, forKey: key) }
            lastCheck = Date()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func show(_ item: JSON) {
        shown += 1
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = item["title"].string ?? "Home Server"
        c.body = item["message"].text
        c.threadIdentifier = item["type"].text
        c.userInfo = ["tab": item["tab"].text]
        let sev = item["severity"].text
        if ["warn", "danger", "error"].contains(sev) { c.sound = .default }
        let req = UNNotificationRequest(identifier: "hs-\(item["id"].text)", content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// The server's tab names / links → the app's sections.
    nonisolated static func pane(for tab: String) -> Pane {
        var t = tab
        if let r = t.range(of: "tab=") { t = String(t[r.upperBound...]) }
        t = String(t.prefix { $0 != "#" && $0 != "&" })
        switch t {
        case "storage": return .files
        case "downloads": return .downloads
        case "stats": return .stats
        case "adguard", "dns": return .dns
        case "security": return .security
        case "settings": return .system
        case "room": return .room
        case "vpn": return .vpn
        default: return .notifications
        }
    }
}

/// Shows notifications while the app is in front too, and opens the right
/// section when one is clicked.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((Pane) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let tab = response.notification.request.content.userInfo["tab"] as? String ?? ""
        let open = onOpen
        let pane = Notifier.pane(for: tab)
        Task { @MainActor in
            open?(pane)
            Platform.activate()
        }
        completionHandler()
    }
}
