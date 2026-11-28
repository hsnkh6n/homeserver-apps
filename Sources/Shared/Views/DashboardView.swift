import Charts
import SwiftUI

@MainActor
struct DashboardView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var ov: JSON = .null
    @ViewState private var bw: JSON = .null
    @ViewState private var svc: JSON = .null
    @ViewState private var notes: JSON = .null
    @ViewState private var error: String?

    var body: some View {
        Page(title: "Dashboard", subtitle: ov["overall"]["label"].text, refresh: load) {
            ErrorLine(text: error)
            attention
            HStack(alignment: .top, spacing: 16) {
                health.frame(maxWidth: .infinity)
                traffic.frame(maxWidth: .infinity)
            }
            disks
            if !svc.object.isEmpty { services }
            if !notes["items"].array.isEmpty { notifications }
        }
        .poll(every: 5) { await loadLive() }
        .poll(every: 20) { await load() }
    }

    func load() async {
        do {
            ov = try await model.api.request("GET", "/dashboard")
            error = nil
        } catch { self.error = error.localizedDescription }
        svc = (try? await model.api.request("GET", "/system/services")) ?? svc
        notes = (try? await model.api.request("GET", "/notifications")) ?? notes
    }

    func loadLive() async {
        bw = (try? await model.api.request("GET", "/system/bandwidth")) ?? bw
    }

    // ------------------------------------------------------------ attention
    var attention: some View {
        let level = ov["overall"]["level"].text
        return Card(title: ov["overall"]["label"].string ?? "Loading…", icon: "checkmark.seal") {
            let items = ov["attention"].array
            if items.isEmpty {
                Text("Nothing needs your attention.").foregroundStyle(.secondary)
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { _, a in
                    HStack(alignment: .top) {
                        Circle().fill(levelColor(a["level"].text)).frame(width: 8, height: 8).padding(.top, 5)
                        Text(a["text"].text)
                        Spacer()
                        if let tab = Pane(rawValue: tabToPane(a["tab"].text)) {
                            Button("Open") { model.selection = tab }.linkButton()
                        }
                    }
                }
            }
        }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(levelColor(level)).frame(width: 4).padding(.vertical, 10)
        }
    }

    func tabToPane(_ tab: String) -> String {
        switch tab {
        case "storage": return "files"
        case "adblock", "dns": return "dns"
        case "settings": return "system"
        case "timemachine", "backup", "backups": return "backups"
        default: return tab
        }
    }

    // ------------------------------------------------------------ health
    var health: some View {
        let h = ov["health"]
        return Card(title: "Server", icon: "cpu") {
            Meter(title: "CPU", value: "\(h["cpu"]["pct"].int ?? 0)%", pct: h["cpu"]["pct"].double ?? 0,
                  sub: "\(h["cpu"]["cores"].text) cores · load \(h["cpu"]["load"].text)"
                      + ((h["cpu"]["iowait"].double ?? 0) >= 5 ? " · \(h["cpu"]["iowait"].text)% waiting on disk" : ""),
                  level: h["cpu"]["level"].text)
            Meter(title: "Memory", value: "\(h["ram"]["pct"].int ?? 0)%", pct: h["ram"]["pct"].double ?? 0,
                  sub: "\(h["ram"]["used"].text) of \(h["ram"]["total"].text)", level: h["ram"]["level"].text)
            Meter(title: "Temperature", value: h["temp"]["label"].text, pct: h["temp"]["pct"].double ?? 0,
                  level: h["temp"]["level"].text)
            Divider()
            KV("Uptime", h["uptime"].string ?? "—")
            KV("LAN", "\(h["lan"]["state"].text) \(h["lan"]["latency"].text)", color: levelColor(h["lan"]["color"].text))
            KV("Address", h["lan"]["ip"].string ?? "—")
            KV("Backup", h["backup"]["label"].string ?? "—", color: levelColor(h["backup"]["level"].text))
            let failed = h["failed_units"].array.map(\.text)
            KV("Failed services", failed.isEmpty ? "None" : failed.joined(separator: ", "),
               color: failed.isEmpty ? .green : .orange)
        }
    }

    // ------------------------------------------------------------ traffic
    struct Sample: Identifiable { let id = UUID(); let t: Date; let v: Double; let dir: String }

    var traffic: some View {
        let hist = bw["history"].array.filter { $0["ts"].double != nil }
        let samples: [Sample] = hist.flatMap { p -> [Sample] in
            let iface = p["wan"].string ?? ""
            let v = p[iface]
            let t = Date(timeIntervalSince1970: p["ts"].double!)
            return [Sample(t: t, v: (v["rx_bps"].double ?? 0) * 8, dir: "Download"),
                    Sample(t: t, v: -(v["tx_bps"].double ?? 0) * 8, dir: "Upload")]
        }
        let last = hist.last ?? .null
        let cur = last[last["wan"].text]
        let tot = bw["totals"][last["wan"].text]
        return Card(title: "Internet", icon: "network") {
            HStack(spacing: 24) {
                VStack(alignment: .leading) {
                    Text("↓ " + Fmt.bitrate(cur["rx_bps"].double)).font(.title2.monospacedDigit()).foregroundStyle(.green)
                    Text("download").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading) {
                    Text("↑ " + Fmt.bitrate(cur["tx_bps"].double)).font(.title2.monospacedDigit()).foregroundStyle(.orange)
                    Text("upload").font(.caption).foregroundStyle(.secondary)
                }
            }
            Chart(samples) { s in
                AreaMark(x: .value("Time", s.t), y: .value("bits/s", s.v))
                    .foregroundStyle(by: .value("Direction", s.dir))
                    .interpolationMethod(.monotone)
            }
            .chartForegroundStyleScale(["Download": Color.green, "Upload": Color.orange])
            .chartYAxis {
                AxisMarks { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text(Fmt.bitrate(abs(d) / 8)) } }
                }
            }
            .frame(height: 150)
            if !tot.isNull {
                Text("Today ↓ \(Fmt.bytes(tot["rx"].double)) · ↑ \(Fmt.bytes(tot["tx"].double))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // ------------------------------------------------------------ disks
    var disks: some View {
        let ds = ov["disks"].object.values.sorted { $0["key"].text < $1["key"].text }
        return Card(title: "Disks", icon: "internaldrive") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 16)], spacing: 14) {
                ForEach(Array(ds.enumerated()), id: \.offset) { _, d in
                    let u = d["usage"]
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(diskName(d["key"].text)).font(.subheadline.weight(.semibold))
                            Spacer()
                            if !d["state"].isNull { Pill(text: d["state"].text, color: d["ok"].isTrue ? .green : .red) }
                        }
                        ProgressView(value: u["pct"].double ?? 0, total: 100).tint(levelColor(u["level"].text))
                        Text(u.isNull ? d["message"].text
                             : "\(u["used"].text) of \(u["total"].text) used · \(u["free"].text) free")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    func diskName(_ key: String) -> String {
        switch key {
        case "system": return "System disk"
        case "gateway", "storage", "cloud": return "Storage disk"
        case "macbackup", "timemachine": return "Mac backup disk"
        default: return key.capitalized
        }
    }

    // ------------------------------------------------------------ services
    var services: some View {
        let state = svc["_state"]
        let keys = svc.object.keys.filter { !$0.hasPrefix("_") }.sorted()
        return Card(title: "Apps", icon: "square.grid.2x2") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 8) {
                ForEach(keys, id: \.self) { k in
                    let up = svc[k].isTrue
                    let st = state[k].text
                    HStack {
                        Circle().fill(up ? Color.green : (st == "missing" ? Color.gray : Color.red)).frame(width: 8, height: 8)
                        Text(k.capitalized)
                        Spacer()
                        Text(up ? "up" : (st == "missing" ? "not installed" : st == "stopped" ? "stopped" : "down"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    // ------------------------------------------------------------ notifications
    var notifications: some View {
        Card(title: "Notifications", icon: "bell",
             trailing: AnyView(Button("Mark all read") {
                 model.run { try await model.api.request("POST", "/notifications/read", json: ["id": "all"]); await load() }
             }.linkButton())) {
            ForEach(Array(notes["items"].array.prefix(12).enumerated()), id: \.offset) { _, n in
                HStack(alignment: .top) {
                    Circle().fill(n["read"].isTrue ? Color.clear : levelColor(n["severity"].text == "info" ? "ok" : n["severity"].text))
                        .frame(width: 7, height: 7).padding(.top, 6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(n["message"].text)
                        Text(n["ago"].text).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
