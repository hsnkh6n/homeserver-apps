import Charts
import SwiftUI

/// The AdGuard tab: protection switch, the block list (services and
/// websites), access requests, and what each device looks up.
@MainActor
struct DNSView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var tab = "overview"
    @ViewState private var prot: JSON = .null
    @ViewState private var summary: JSON = .null
    @ViewState private var top: JSON = .null
    @ViewState private var devices: JSON = .null
    @ViewState private var bl: JSON = .null
    @ViewState private var reqs: JSON = .null
    @ViewState private var days = 7
    @ViewState private var error: String?
    @ViewState private var newDomain = ""
    @ViewState private var serviceQuery = ""

    var body: some View {
        Page(title: "Ad blocking & DNS", subtitle: prot["enabled"].isTrue ? "Protection on" : "Protection off", refresh: load) {
            Picker("", selection: $tab) {
                Text("Overview").tag("overview")
                Text("Block list").tag("blocklist")
                Text("Requests\(reqs["pending"].array.isEmpty ? "" : " (\(reqs["pending"].array.count))")").tag("requests")
                Text("Devices").tag("devices")
            }
            .pickerStyle(.segmented).frame(maxWidth: 560)
            ErrorLine(text: error)
            switch tab {
            case "blocklist": blocklist
            case "requests": requests
            case "devices": deviceList
            default: overview
            }
        }
        .task(id: "\(days)-\(tab)") { await load() }
    }

    func load() async {
        do {
            async let p = model.api.request("GET", "/dns/protection")
            async let s = model.api.request("GET", "/dns/summary", query: ["days": String(days)])
            async let t = model.api.request("GET", "/dns/top-blocked", query: ["days": String(days), "limit": "15"])
            async let r = model.api.request("GET", "/dns/requests")
            prot = try await p
            summary = try await s
            top = try await t
            reqs = try await r
            error = nil
        } catch { self.error = error.localizedDescription }
        if tab == "blocklist" || bl.isNull { bl = (try? await model.api.request("GET", "/dns/blocklist")) ?? bl }
        if tab == "devices" || devices.isNull {
            devices = (try? await model.api.request("GET", "/dns/devices", query: ["days": String(days)])) ?? devices
        }
    }

    func setProtection(_ enabled: Bool, minutes: Int? = nil) async throws {
        var body: [String: Any] = ["enabled": enabled]
        if let minutes { body["minutes"] = minutes }
        prot = try await model.api.request("POST", "/dns/protection", json: body)
        model.flash(enabled ? "Ad blocking is on." : (minutes.map { "Paused for \($0) min." } ?? "Ad blocking is off."))
    }

    // ------------------------------------------------------------------ overview
    struct Day: Identifiable { let id = UUID(); let day: String; let n: Double; let kind: String }

    var overview: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: "Protection", icon: "shield.lefthalf.filled") {
                if !prot["configured"].isTrue {
                    Text("AdGuard isn't configured on the server.").foregroundStyle(.secondary)
                } else if !prot["reachable"].isTrue {
                    ErrorLine(text: prot["error"].string ?? "AdGuard isn't answering.")
                } else {
                    HStack {
                        Circle().fill(prot["enabled"].isTrue ? Color.green : Color.orange).frame(width: 10, height: 10)
                        Text(prot["enabled"].isTrue ? "On" : ((prot["paused_ms"].double ?? 0) > 0
                             ? "Paused · back in \(Fmt.duration((prot["paused_ms"].double ?? 0) / 1000))" : "Off"))
                            .font(.title3.weight(.semibold))
                        Spacer()
                        if prot["enabled"].isTrue {
                            Menu("Pause") {
                                ForEach([5, 15, 30, 60, 120], id: \.self) { m in
                                    Button("\(m) minutes") { model.run { try await setProtection(false, minutes: m) } }
                                }
                            }
                            .frame(width: 90)
                            AsyncButton(title: "Turn off", role: .destructive, confirm: "Turn ad blocking off until you turn it on again?") {
                                try await setProtection(false)
                            }
                        } else {
                            AsyncButton(title: "Turn on", icon: "shield.fill") { try await setProtection(true) }
                        }
                    }
                    Text("AdGuard \(prot["version"].text)").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Period").foregroundStyle(.secondary)
                Picker("", selection: $days) {
                    Text("Today").tag(1); Text("7 days").tag(7); Text("30 days").tag(30)
                }
                .pickerStyle(.segmented).frame(maxWidth: 260)
            }
            Card(title: "DNS requests", icon: "chart.bar") {
                let total = summary["total"].double ?? 0, blocked = summary["blocked"].double ?? 0
                HStack(spacing: 30) {
                    VStack(alignment: .leading) { Text(Int(total).formatted()).font(.title2); Text("requests").font(.caption).foregroundStyle(.secondary) }
                    VStack(alignment: .leading) {
                        Text(Int(blocked).formatted()).font(.title2).foregroundStyle(.red)
                        Text("blocked · \(total > 0 ? String(format: "%.1f", blocked / total * 100) : "0")%").font(.caption).foregroundStyle(.secondary)
                    }
                }
                let pts = summary["daily"].array.flatMap { d -> [Day] in
                    [Day(day: String(d["day"].text.suffix(5)), n: (d["total"].double ?? 0) - (d["blocked"].double ?? 0), kind: "Allowed"),
                     Day(day: String(d["day"].text.suffix(5)), n: d["blocked"].double ?? 0, kind: "Blocked")]
                }
                Chart(pts) { p in
                    BarMark(x: .value("Day", p.day), y: .value("Requests", p.n)).foregroundStyle(by: .value("", p.kind))
                }
                .chartForegroundStyleScale(["Allowed": Color.accentColor.opacity(0.6), "Blocked": Color.red])
                .frame(height: 160)
            }
            Card(title: "Most blocked", icon: "hand.raised") {
                ForEach(Array(top["domains"].array.enumerated()), id: \.offset) { _, d in
                    KV(d["domain"].string ?? d["name"].text, d["count"].string ?? d["blocked"].text)
                }
                if top["domains"].array.isEmpty { Text("Nothing blocked in this period.").foregroundStyle(.secondary) }
            }
        }
    }

    // ------------------------------------------------------------------ block list
    func setBlocked(_ body: [String: Any]) async throws {
        bl = try await model.api.request("POST", "/dns/blocklist", json: body)
    }

    var blocklist: some View {
        let blocked = Set(bl["blocked"].array.map(\.text))
        let services = bl["services"].array.filter {
            serviceQuery.isEmpty || $0["name"].text.localizedCaseInsensitiveContains(serviceQuery)
        }
        return VStack(alignment: .leading, spacing: 16) {
            if !bl["error"].isNull { ErrorLine(text: bl["error"].string) }
            Card(title: "Blocked websites", icon: "globe") {
                HStack {
                    TextField("roblox.com", text: $newDomain).onSubmit { addDomain() }
                    Button("Block") { addDomain() }.disabled(newDomain.isEmpty)
                }
                ForEach(bl["domains"].array.map(\.text), id: \.self) { d in
                    HStack {
                        Text(d)
                        Spacer()
                        AsyncButton(title: "Unblock") { try await setBlocked(["domain": d, "blocked": false]) }
                    }
                }
            }
            if !bl["approved"].array.isEmpty {
                Card(title: "Allowed for now (approved requests)", icon: "clock") {
                    ForEach(Array(bl["approved"].array.enumerated()), id: \.offset) { _, a in
                        HStack {
                            Text(a["label"].string ?? a["key"].text)
                            Text("until \(Fmt.date(a["until"].double))").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            AsyncButton(title: "End now") {
                                try await model.api.request("POST", "/dns/approvals/revoke", json: ["kind": a["kind"].text, "key": a["key"].text])
                                await load()
                            }
                        }
                    }
                }
            }
            Card(title: "Apps and services", icon: "square.grid.3x3") {
                TextField("Search services", text: $serviceQuery)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], spacing: 6) {
                    ForEach(Array(services.enumerated()), id: \.offset) { _, s in
                        let id = s["id"].text
                        Toggle(isOn: Binding(get: { blocked.contains(id) }, set: { v in
                            model.run { try await setBlocked(["service": id, "blocked": v]) }
                        })) {
                            Text(s["name"].text).lineLimit(1)
                        }
                        .checkboxToggle()
                    }
                }
            }
            if !bl["blockpage"].isNull { JSONTree(json: bl["blockpage"], label: "Block page") }
        }
    }

    func addDomain() {
        let d = newDomain.trimmingCharacters(in: .whitespaces)
        guard !d.isEmpty else { return }
        model.run("Blocked \(d).") { try await setBlocked(["domain": d, "blocked": true]); newDomain = "" }
    }

    // ------------------------------------------------------------------ requests
    var requests: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: "Waiting for you", icon: "hand.raised") {
                if reqs["pending"].array.isEmpty { Text("No requests.").foregroundStyle(.secondary) }
                ForEach(Array(reqs["pending"].array.enumerated()), id: \.offset) { _, r in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r["label"].string ?? r["key"].text).font(.headline)
                            Text([r["who"].string, r["device"].string ?? r["client_ip"].string, Fmt.ago(r["ts"].double)]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                            if let n = r["note"].string, !n.isEmpty { Text("“\(n)”").italic() }
                        }
                        Spacer()
                        AsyncButton(title: "Allow 24 h", icon: "checkmark") { try await decide(r, "approve") }
                        AsyncButton(title: "Deny", icon: "xmark", role: .destructive) { try await decide(r, "deny") }
                    }
                    Divider()
                }
            }
            Card(title: "History", icon: "clock") {
                ForEach(Array(reqs["history"].array.enumerated()), id: \.offset) { _, r in
                    KV(r["label"].string ?? r["key"].text, "\(r["status"].text) · \(Fmt.ago(r["decided_ts"].double ?? r["ts"].double))")
                }
            }
        }
    }

    func decide(_ r: JSON, _ action: String) async throws {
        reqs = try await model.api.request("POST", "/dns/requests/\(r["id"].text)", json: ["action": action])
        model.flash(action == "approve" ? "Allowed for 24 hours." : "Denied.")
    }

    // ------------------------------------------------------------------ devices
    var deviceList: some View {
        Card(title: "Devices", icon: "laptopcomputer.and.iphone") {
            Table(devices["devices"].array.map { Row(j: $0) }) {
                TableColumn("Device") { (r: Row) in
                    VStack(alignment: .leading) {
                        Text(r.j["name"].string.flatMap { $0.isEmpty ? nil : $0 } ?? r.j["ip"].text)
                        Text("\(r.j["ip"].text) · \(r.j["network"].text)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                TableColumn("Requests") { (r: Row) in Text(Int(r.j["total"].double ?? 0).formatted()).monospacedDigit() }
                TableColumn("Blocked") { (r: Row) in Text(Int(r.j["blocked"].double ?? 0).formatted()).monospacedDigit() }
                TableColumn("Last seen") { (r: Row) in Text(Fmt.ago(r.j["last_seen"].double)) }
                TableColumn("") { (r: Row) in
                    Button("Export CSV") { export(r.j["ip"].text) }.linkButton()
                }
            }
            .frame(minHeight: 360)
        }
    }

    struct Row: Identifiable { let j: JSON; var id: String { j["ip"].text } }

    func export(_ ip: String) {
        model.run("Saved.") {
            try await Platform.save(name: "dns-\(ip.replacingOccurrences(of: ":", with: "-"))-\(days)d.csv") { url in
                try await model.api.download("/dns/export/\(ip).csv", query: ["days": String(days)], to: url)
            }
        }
    }
}
