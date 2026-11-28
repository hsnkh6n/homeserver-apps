import SwiftUI

/// A settings form that posts to one of the panel's form endpoints at its
/// /api/v1 address (api_v1._form_view): JSON in, {ok, message, …} out,
/// plus any value the server shows only once (a new key, a login link).
struct FormField: Identifiable {
    enum Kind { case text, secret, toggle, picker([(String, String)]) }
    let name: String
    let label: String
    var kind: Kind = .text
    var initial: String = ""
    var id: String { name }
}

@MainActor
struct FormAction: View {
    var title: String
    var icon: String = "slider.horizontal.3"
    var note: String = ""
    var path: String
    var fields: [FormField]
    var fixed: [String: Any] = [:]
    var submit: String = "Save"
    var confirm: String? = nil
    var destructive = false
    var after: (() async -> Void)? = nil

    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var values: [String: String] = [:]
    @ViewState private var toggles: [String: Bool] = [:]
    @ViewState private var once: [(String, String)] = []

    var body: some View {
        Card(title: title, icon: icon) {
            if !note.isEmpty { Text(note).font(.callout).foregroundStyle(.secondary) }
            if !fields.isEmpty {
                Form {
                    ForEach(fields) { f in
                        switch f.kind {
                        case .text: TextField(f.label, text: bind(f))
                        case .secret: SecureField(f.label, text: bind(f))
                        case .toggle: Toggle(f.label, isOn: bindToggle(f))
                        case .picker(let opts):
                            Picker(f.label, selection: bind(f)) {
                                ForEach(opts, id: \.0) { Text($0.1).tag($0.0) }
                            }
                        }
                    }
                }
                .columnsForm()
            }
            HStack {
                Spacer()
                AsyncButton(title: submit, role: destructive ? .destructive : nil, confirm: confirm) { try await send() }
            }
            ForEach(Array(once.enumerated()), id: \.offset) { _, kv in
                HStack {
                    Text(kv.0).foregroundStyle(.secondary)
                    Text(kv.1).font(.system(.callout, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                    Spacer()
                    Button("Copy") { Platform.copy(kv.1) }
                    if kv.1.hasPrefix("http") { Button("Open") { if let u = URL(string: kv.1) { Platform.open(u) } } }
                }
                .padding(8)
                .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .onAppear {
            for f in fields where values[f.name] == nil && toggles[f.name] == nil {
                if case .toggle = f.kind { toggles[f.name] = f.initial == "1" } else { values[f.name] = f.initial }
            }
        }
    }

    func bind(_ f: FormField) -> Binding<String> {
        Binding(get: { values[f.name] ?? f.initial }, set: { values[f.name] = $0 })
    }

    func bindToggle(_ f: FormField) -> Binding<Bool> {
        Binding(get: { toggles[f.name] ?? (f.initial == "1") }, set: { toggles[f.name] = $0 })
    }

    func send() async throws {
        var body = fixed
        for f in fields {
            if case .toggle = f.kind { body[f.name] = toggles[f.name] ?? (f.initial == "1") } else { body[f.name] = values[f.name] ?? f.initial }
        }
        let j: JSON
        do {
            j = try await model.api.request("POST", path, json: body)
        } catch AppError.api(_, _, let m, let b) where !b["messages"].isNull {
            throw AppError.message(b["messages"].array.map(\.text).joined(separator: " ").isEmpty ? m
                                   : b["messages"].array.map(\.text).joined(separator: " "))
        }
        once = [("inbox_key", "Inbox key"), ("widget_key", "Widget key"), ("otpauth_uri", "Authenticator link"),
                ("login_url", "Tailscale sign-in"), ("peer_id", "New device id")]
            .compactMap { k, label in j[k].string.map { (label, $0) } }
        model.flash(j["message"].string ?? "Saved.", error: j["ok"].bool == false)
        for f in fields { if case .secret = f.kind { values[f.name] = "" } }
        if j["signed_out"].isTrue {
            model.banner = "That change signed this app out. Pair it again."
        }
        await after?()
    }
}
