import SwiftUI

/// Dorm control: the room's lights and sensors through /api/v1/room/*. The
/// server holds the broker password and speaks MQTT; this only polls the
/// state and sends commands.
@MainActor
struct RoomView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var s: JSON = .null
    @ViewState private var error: String?
    @ViewState private var editing: String?
    @ViewAppStorage("room.unit") private var unit = "F"

    var body: some View {
        Page(title: s["name"].string ?? "Room", subtitle: s["connected"].isTrue ? "connected" : (s["error"].string ?? "connecting…")) {
            ErrorLine(text: error)
            HStack(spacing: 16) {
                climate("Inside", s["indoor"], icon: "house")
                climate("Outside", s["outdoor"], icon: "cloud.sun")
            }
            Picker("Units", selection: $unit) { Text("°F").tag("F"); Text("°C").tag("C") }
                .pickerStyle(.segmented).frame(width: 120)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 14)], spacing: 14) {
                ForEach(Array(s["lights"].array.enumerated()), id: \.offset) { _, l in tile(l) }
            }
            HStack {
                AsyncButton(title: "Everything off", icon: "power") {
                    try await model.api.action("POST", "/room/all-off", json: [:])
                    model.flash("Everything off.")
                    await load()
                }
                if model.isAdmin {
                    AsyncButton(title: "Recalibrate presence sensors", icon: "sensor") {
                        let j = try await model.api.request("POST", "/room/recalibrate", json: [:])
                        model.flash(j["message"].string ?? "Recalibrating.")
                    }
                }
            }
            Card(title: "System", icon: "cpu") {
                KV("Broker", s["connected"].isTrue ? "connected" : (s["error"].string ?? "connecting"))
                KV("Last message", s["last_message_age"].isNull ? "none yet" : ago(s["last_message_age"].double))
                ForEach(s["boards"].object.keys.sorted(), id: \.self) { b in
                    let up = s["boards"][b]
                    KV(b.uppercased(), up.isNull ? "no word yet" : (up.isTrue ? "online" : "offline"),
                       color: up.isTrue ? .green : .secondary)
                }
                ForEach(s["presence"].object.keys.sorted(), id: \.self) { b in
                    let p = s["presence"][b]
                    KV("Presence \(b.uppercased())", (p["present"].isTrue ? "someone moving" : "still") + " · " + ago(p["age"].double))
                }
            }
        }
        .poll(every: 2) { await load() }
        .sheet(item: Binding(get: { editing.map { IDWrap(id: $0) } }, set: { editing = $0?.id })) { w in
            LightSheet(key: w.id, state: $s, send: send)
        }
    }

    struct IDWrap: Identifiable { let id: String }

    func load() async {
        do {
            let j = try await model.api.request("GET", "/room/state")
            if j["ok"].isTrue { s = j; error = nil } else { error = j["message"].string }
        } catch { self.error = error.localizedDescription }
    }

    func send(_ key: String, _ patch: [String: Any]) {
        model.run {
            let j = try await model.api.request("POST", "/room/light/\(key)", json: patch)
            if j["ok"].bool == false { throw AppError.message(j["message"].string ?? "That didn't work.") }
            await load()
        }
    }

    func show(_ c: Double) -> String { String(format: "%.1f°%@", unit == "C" ? c : c * 9 / 5 + 32, unit) }
    func ago(_ s: Double?) -> String {
        guard let s else { return "" }
        return s < 5 ? "just now" : s < 90 ? "\(Int(s)) s ago" : "\(Int(s / 60)) min ago"
    }

    func climate(_ title: String, _ c: JSON, icon: String) -> some View {
        Card(title: title, icon: icon) {
            Text(c["temp"].double.map(show) ?? "–").font(.system(size: 34, weight: .semibold).monospacedDigit())
            Text([c["humidity"].double.map { "\(Int($0))% humidity" }, c["desc"].string,
                  c["fresh"].isNull ? nil : (c["fresh"].isTrue ? ago(c["age"].double) : "stale")]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func tile(_ l: JSON) -> some View {
        let on = l["on"].isTrue && l["alive"].isTrue
        let glow: Color = l["colour"].isTrue ? Color(hex: l["color"].text) ?? .purple : .yellow
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: on ? "lightbulb.fill" : "lightbulb").font(.title2).foregroundStyle(on ? glow : .secondary)
                Spacer()
                if l["alive"].isTrue && (l["dimmable"].bool != false || l["colour"].isTrue || l["groups"].isTrue) {
                    Button("Adjust") { editing = l["key"].text }.linkButton()
                }
            }
            Text(l["label"].text).font(.headline)
            Text(sub(l)).font(.caption).foregroundStyle(.secondary)
            ProgressView(value: on && l["dimmable"].bool != false ? (l["brightness"].double ?? 0) : 0, total: 255).tint(glow)
        }
        .padding(14)
        .background(on ? glow.opacity(0.12) : Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(on ? glow.opacity(0.5) : Color.secondary.opacity(0.2)))
        .opacity(l["alive"].isTrue ? 1 : 0.5)
        .contentShape(Rectangle())
        .onTapGesture { if l["alive"].isTrue { send(l["key"].text, ["on": !l["on"].isTrue]) } }
    }

    func sub(_ l: JSON) -> String {
        if !l["alive"].isTrue { return "offline" }
        if !l["on"].isTrue { return "off" }
        var parts = [l["dimmable"].bool == false ? "on" : "\(Int(((l["brightness"].double ?? 0) / 255 * 100).rounded()))%"]
        if l["colour"].isTrue, let e = l["effect"].string, e != "solid" { parts.append(e) }
        if l["groups"].isTrue, let m = l["mode"].string, m != "both" { parts.append("group \(m.uppercased())") }
        return parts.joined(separator: " · ")
    }
}

@MainActor
struct LightSheet: View {
    let key: String
    @ViewBinding var state: JSON
    var send: (String, [String: Any]) -> Void
    @ViewEnvironment(\.dismiss) private var dismiss
    @ViewState private var brightness: Double = 0
    @ViewState private var color = Color.white

    var light: JSON { state["lights"].array.first { $0["key"].text == key } ?? .null }

    var body: some View {
        let l = light
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(l["label"].text).font(.title2.bold())
                Spacer()
                Toggle("On", isOn: Binding(get: { l["on"].isTrue }, set: { send(key, ["on": $0]) })).toggleStyle(.switch)
            }
            if l["dimmable"].bool != false {
                VStack(alignment: .leading) {
                    Text("Brightness \(Int(brightness / 255 * 100))%")
                    Slider(value: $brightness, in: 1...255, onEditingChanged: { editing in
                        if !editing { send(key, ["brightness": Int(brightness)]) }
                    })
                }
            }
            if l["colour"].isTrue {
                Text("Colour").font(.headline)
                HStack {
                    ForEach(state["swatches"].array.map(\.text), id: \.self) { hex in
                        Circle().fill(Color(hex: hex) ?? .gray).frame(width: 26, height: 26)
                            .overlay(Circle().strokeBorder(hex == l["color"].text ? Color.primary : .clear, lineWidth: 2))
                            .onTapGesture { send(key, ["color": hex]) }
                    }
                    ColorPicker("", selection: $color, supportsOpacity: false)
                        .onChange(of: color) { _, c in send(key, ["color": c.hex]) }
                }
                Picker("Effect", selection: Binding(get: { l["effect"].text }, set: { send(key, ["effect": $0, "on": true]) })) {
                    ForEach(state["effects"].array.map(\.text), id: \.self) { Text($0.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            if l["groups"].isTrue {
                Picker("Group", selection: Binding(get: { l["mode"].text }, set: { send(key, ["mode": $0, "on": true]) })) {
                    ForEach(state["modes"].array.map(\.text), id: \.self) { m in
                        Text(["both": "Both", "a": "Group A", "b": "Group B"][m] ?? m).tag(m)
                    }
                }
                .pickerStyle(.segmented)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .macFrame(width: 440)
        .onAppear {
            brightness = max(1, light["brightness"].double ?? 128)
            color = Color(hex: light["color"].text) ?? .white
        }
    }
}

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    var hex: String {
        let (r, g, b) = rgb
        return String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}
