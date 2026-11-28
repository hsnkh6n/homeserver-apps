import SwiftUI

/// Push notifications: what the server sends to this Mac, when, and the
/// list of recent ones.
@MainActor
struct NotificationsView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var s: JSON = .null
    @ViewState private var recent: JSON = .null
    @ViewState private var error: String?
    @ViewState private var appPush = true
    @ViewState private var quietOn = false
    @ViewState private var quietStart = Self.time("23:00")
    @ViewState private var quietEnd = Self.time("07:00")
    @ViewState private var urgent = true
    @ViewState private var cats: [String: Bool] = [:]
    @ViewState private var temp = 75.0
    @ViewState private var tgOn = false
    @ViewState private var tgChat = ""
    @ViewState private var tgToken = ""
    @ViewState private var whOn = false
    @ViewState private var whURL = ""

    var body: some View {
        @ViewBindable var notifier = model.notifier
        Page(title: "Notifications", subtitle: s["quiet_now"].isTrue ? "Quiet hours now" : "", refresh: load) {
            ErrorLine(text: error)
            Card(title: "This \(Platform.noun)", icon: Platform.isMac ? "laptopcomputer" : "iphone") {
                Toggle("Show notifications from the server on this \(Platform.noun)", isOn: $notifier.enabledHere)
                switch model.notifier.permission {
                case "denied":
                    HStack {
                        Label("\(Platform.isMac ? "macOS" : Platform.name) is blocking them.", systemImage: "bell.slash").foregroundStyle(.orange)
                        Button("Open Notification settings") { Platform.openNotificationSettings() }
                    }
                case "unavailable":
                    Label("Run the app from /Applications (./build-app.sh install) to get notifications.",
                          systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                default:
                    EmptyView()
                }
                if let d = model.notifier.lastCheck {
                    Text("Checked \(d.formatted(date: .omitted, time: .standard)) · every 20 s while the app runs (menu bar too)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let e = model.notifier.lastError { ErrorLine(text: e) }
                AsyncButton(title: "Send a test notification", icon: "paperplane") {
                    let j = try await model.api.request("POST", "/push/test", json: [:])
                    model.flash(j["message"].string ?? "Sent.")
                    try? await Task.sleep(for: .seconds(1))
                    await model.notifier.check(model.api)
                }
            }

            Card(title: "What the server sends", icon: "bell.badge") {
                Toggle("Send notifications to the apps", isOn: $appPush)
                HStack {
                    Toggle("Quiet hours", isOn: $quietOn)
                    DatePicker("from", selection: $quietStart, displayedComponents: .hourAndMinute).disabled(!quietOn)
                    DatePicker("to", selection: $quietEnd, displayedComponents: .hourAndMinute).disabled(!quietOn)
                }
                Toggle("Warnings still come through in quiet hours (disk failing, threats, sign-ins from outside)", isOn: $urgent)
                    .disabled(!quietOn)
                Divider()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(Array(s["categories"].array.enumerated()), id: \.offset) { _, c in
                        let key = c["key"].text
                        Toggle(isOn: Binding(get: { cats[key] ?? c["enabled"].isTrue }, set: { cats[key] = $0 })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c["label"].text)
                                Text(c["blurb"].text).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .checkboxToggle()
                    }
                }
                HStack {
                    Text("Too hot at")
                    Slider(value: $temp, in: 50...95, step: 1).frame(maxWidth: 220)
                    Text("\(Int(temp)) °C").monospacedDigit()
                }
                DisclosureGroup("Also send to Telegram or a webhook (optional)") {
                    Toggle("Telegram", isOn: $tgOn)
                    TextField("Chat id", text: $tgChat)
                    SecureField(s["telegram_token_set"].isTrue ? "Bot token saved — leave empty to keep" : "Bot token", text: $tgToken)
                    Toggle("Webhook", isOn: $whOn)
                    TextField("https://…", text: $whURL)
                }
                HStack {
                    Spacer()
                    AsyncButton(title: "Save", icon: "checkmark") { try await save() }
                }
            }

            Card(title: "Recent", icon: "clock",
                 trailing: AnyView(AsyncButton(title: "Mark all read") {
                     try await model.api.request("POST", "/notifications/read", json: ["id": "all"])
                     await load()
                 })) {
                if recent["items"].array.isEmpty { Text("Nothing yet.").foregroundStyle(.secondary) }
                ForEach(Array(recent["items"].array.enumerated()), id: \.offset) { _, n in
                    HStack(alignment: .top) {
                        Circle().fill(n["read"].isTrue ? Color.clear : levelColor(n["severity"].text == "info" ? "ok" : n["severity"].text))
                            .frame(width: 7, height: 7).padding(.top, 6)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(n["message"].text)
                            Text(n["ago"].text).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open") { model.selection = Notifier.pane(for: n["tab"].text) }.linkButton()
                    }
                }
            }
        }
        .task { await load() }
    }

    static func time(_ hhmm: String) -> Date {
        let p = hhmm.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: p.first ?? 0, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
    }

    static func hhmm(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    func load() async {
        do {
            s = try await model.api.request("GET", "/push/settings")
            error = nil
            appPush = s["app_push"].isTrue
            let qs = s["push_quiet_start"].text, qe = s["push_quiet_end"].text
            quietOn = !qs.isEmpty && !qe.isEmpty
            if quietOn { quietStart = Self.time(qs); quietEnd = Self.time(qe) }
            urgent = s["push_quiet_urgent"].bool ?? true
            cats = [:]
            temp = s["temp_threshold"].double ?? 75
            tgOn = s["telegram_enabled"].isTrue
            tgChat = s["telegram_chat_id"].text
            whOn = s["webhook_enabled"].isTrue
            whURL = s["webhook_url"].text
        } catch { self.error = error.localizedDescription }
        recent = (try? await model.api.request("GET", "/notifications")) ?? recent
    }

    func save() async throws {
        var body: [String: Any] = [
            "app_push": appPush,
            "push_quiet_start": quietOn ? Self.hhmm(quietStart) : "",
            "push_quiet_end": quietOn ? Self.hhmm(quietEnd) : "",
            "push_quiet_urgent": urgent,
            "temp_threshold": Int(temp),
            "telegram_enabled": tgOn, "telegram_chat_id": tgChat,
            "webhook_enabled": whOn, "webhook_url": whURL,
        ]
        if !cats.isEmpty { body["categories"] = cats }
        if !tgToken.isEmpty { body["telegram_bot_token"] = tgToken }
        s = try await model.api.request("POST", "/push/settings", json: body)
        tgToken = ""
        model.flash("Push notifications saved.")
        await load()
    }
}
