import Charts
import SwiftUI

@MainActor
struct StatsView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var range = "24h"
    @ViewState private var data: JSON = .null
    @ViewState private var error: String?
    private let ranges = ["1h", "6h", "24h", "3d", "7d", "30d", "90d", "1y"]

    struct Point: Identifiable { let id = UUID(); let t: Date; let v: Double; let series: String }

    var body: some View {
        Page(title: "Stats", subtitle: "Usage history", refresh: load) {
            Picker("Range", selection: $range) {
                ForEach(ranges, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 520)
            ErrorLine(text: error)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 420), spacing: 16)], spacing: 16) {
                chart("CPU", unit: "%", max: 100, series: [("Average", "cpu"), ("Peak", "cpu_max"), ("Waiting on disk", "iowait")])
                chart("Memory", unit: "%", max: 100, series: [("Used", "ram")])
                chart("Temperature", unit: "°C", series: [("CPU", "temp"), ("Storage disk", "gw_temp"),
                                                          ("Mac backup disk", "mb_temp"), ("System disk", "sys_temp")])
                chartFB("Internet", unit: "bps", series: [("Download", "inet_rx", "rx"), ("Upload", "inet_tx", "tx")])
                chart("Ethernet", unit: "bps", series: [("In", "eth_rx"), ("Out", "eth_tx")])
                chart("Wi-Fi", unit: "bps", series: [("In", "wifi_rx"), ("Out", "wifi_tx")])
                chart("CPU power", unit: "W", series: [("Package", "cpu_w")])
            }
            if !data["stats"].isNull { JSONTree(json: data["stats"], label: "Summary for this range") }
            if !data["forecast"].isNull { JSONTree(json: data["forecast"], label: "Disk space forecast") }
        }
        .task(id: range) { await load() }
    }

    func load() async {
        do {
            data = try await model.api.request("GET", "/stats/metrics", query: ["range": range])
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func values(_ key: String, fallback: String? = nil) -> [Double?] {
        let s = data["series"]
        let a = s[key].array.map(\.double)
        guard let fb = fallback else { return a }
        let b = s[fb].array.map(\.double)
        return (0..<max(a.count, b.count)).map { i in
            (i < a.count ? a[i] : nil) ?? (i < b.count ? b[i] : nil)
        }
    }

    func chart(_ title: String, unit: String, max: Double? = nil, series: [(String, String)]) -> some View {
        chartFB(title, unit: unit, max: max, series: series.map { ($0.0, $0.1, nil) })
    }

    func chartFB(_ title: String, unit: String, max: Double? = nil, series: [(String, String, String?)]) -> some View {
        let ts = data["series"]["ts"].array.compactMap(\.double).map { Date(timeIntervalSince1970: $0) }
        var points: [Point] = []
        for (label, key, fb) in series {
            let vals = values(key, fallback: fb)
            for (i, t) in ts.enumerated() where i < vals.count {
                if let v = vals[i] { points.append(Point(t: t, v: unit == "bps" ? v * 8 : v, series: label)) }
            }
        }
        let latest = series.compactMap { s -> String? in
            guard let v = values(s.1, fallback: s.2).last(where: { $0 != nil }) ?? nil else { return nil }
            return "\(s.0) " + format(unit == "bps" ? v * 8 : v, unit)
        }.joined(separator: " · ")
        return Card(title: title) {
            if points.isEmpty {
                Text("No data for this range yet.").foregroundStyle(.secondary).frame(height: 160)
            } else {
                Text(latest).font(.caption).foregroundStyle(.secondary)
                Chart(points) { p in
                    LineMark(x: .value("Time", p.t), y: .value(unit, p.v))
                        .foregroundStyle(by: .value("Series", p.series))
                        .interpolationMethod(.monotone)
                }
                .chartYScale(domain: 0...(max ?? (points.map(\.v).max() ?? 1) * 1.1 + 0.0001))
                .chartYAxis {
                    AxisMarks { v in
                        AxisGridLine()
                        AxisValueLabel { if let d = v.as(Double.self) { Text(format(d, unit)) } }
                    }
                }
                .frame(height: 170)
            }
        }
    }

    func format(_ v: Double, _ unit: String) -> String {
        switch unit {
        case "bps": return Fmt.bitrate(v / 8)
        case "%": return String(format: "%.0f%%", v)
        case "°C": return String(format: "%.0f °C", v)
        case "W": return String(format: "%.1f W", v)
        default: return String(format: "%.1f", v)
        }
    }
}
