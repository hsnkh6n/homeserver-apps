import AppKit
import SwiftUI

/// The menu-bar extra: is the server OK, and a few one-click things.
@MainActor
struct MenuBarStatus: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewEnvironment(\.openWindow) private var openWindow
    @ViewState private var ov: JSON = .null
    @ViewState private var dl: JSON = .null

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "server.rack")
                Text("Home Server").font(.headline)
                Spacer()
                Text(model.online ? (model.route?.rawValue ?? "connected") : "reconnecting…")
                    .font(.caption).foregroundStyle(model.online ? Color.secondary : Color.orange)
            }
            if !model.paired {
                Text("Not paired yet.").foregroundStyle(.secondary)
            } else {
                Text(ov["overall"]["label"].string ?? "…").foregroundStyle(levelColor(ov["overall"]["level"].text))
                let h = ov["health"]
                Meter(title: "CPU", value: "\(h["cpu"]["pct"].int ?? 0)%", pct: h["cpu"]["pct"].double ?? 0, level: h["cpu"]["level"].text)
                Meter(title: "Memory", value: "\(h["ram"]["pct"].int ?? 0)%", pct: h["ram"]["pct"].double ?? 0, level: h["ram"]["level"].text)
                KV("Temperature", h["temp"]["label"].string ?? "—")
                if (dl["stat"]["active"].int ?? 0) > 0 {
                    KV("Downloading", "\(dl["stat"]["active"].text) · \(Fmt.rate(dl["stat"]["down"].double))")
                }
                if model.cloud.config.enabled {
                    HStack {
                        KV("Cloud folder", model.cloud.status)
                        Button { model.cloud.syncNow() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("Sync now")
                    }
                }
            }
            Divider()
            HStack {
                if model.cloud.config.enabled {
                    Button("Cloud folder") { Platform.reveal(model.cloud.localURL) }
                }
                Button("Open Home Server") {
                    openWindow(id: "main")
                    Platform.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 300)
        .task {
            guard model.paired else { return }
            ov = (try? await model.api.request("GET", "/dashboard")) ?? .null
            if model.isAdmin || model.access.contains("downloads") {
                dl = (try? await model.api.request("GET", "/downloads/list")) ?? .null
            }
        }
    }
}
