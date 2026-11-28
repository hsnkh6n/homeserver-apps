import SwiftUI

@MainActor
struct AccountsView: View {
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var d: JSON = .null
    @ViewState private var error: String?
    @ViewState private var newUser = ""
    @ViewState private var newPass = ""
    @ViewState private var editing: JSON?

    var body: some View {
        Page(title: "Accounts", subtitle: "\(d["users"].array.count) accounts", refresh: load) {
            ErrorLine(text: error)
            Card(title: "Accounts", icon: "person.2") {
                ForEach(Array(d["users"].array.enumerated()), id: \.offset) { _, u in
                    HStack {
                        Image(systemName: u["builtin"].isTrue ? "crown" : "person")
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(u["username"].text).font(.body.weight(.medium))
                                Pill(text: u["role"].text, color: u["role"].text == "admin" ? .purple : .blue)
                                if u["disabled"].isTrue { Pill(text: "disabled", color: .red) }
                            }
                            Text("last sign-in \(Fmt.ago(u["last_login"].double)) · \(u["passkeys"].text) passkey(s)"
                                 + (u["builtin"].isTrue ? "" : " · " + u["access"].array.map(\.text).joined(separator: ", ")))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !u["builtin"].isTrue {
                            Button("Edit…") { editing = u }
                        }
                    }
                    Divider()
                }
            }
            Card(title: "New user account", icon: "person.badge.plus") {
                Text("User accounts can't change passwords or settings and never see admin-only folders or the Mac backup disk.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("Username", text: $newUser)
                    SecureField("Password (12+ characters)", text: $newPass)
                    AsyncButton(title: "Create") {
                        try await model.api.request("POST", "/users", json: ["username": newUser, "password": newPass])
                        model.flash("Created \(newUser).")
                        newUser = ""; newPass = ""
                        await load()
                    }
                    .disabled(newUser.isEmpty || newPass.count < 12)
                }
            }
            Text("Admin-only folders: \(d["admin_only_folders"].array.map(\.text).joined(separator: ", "))")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { await load() }
        .sheet(item: Binding(get: { editing.map { Wrap(j: $0) } }, set: { editing = $0?.j })) { w in
            UserEditor(user: w.j, services: d["services"].array) { _ in Task { await load() } }
        }
    }

    struct Wrap: Identifiable { let j: JSON; var id: String { j["id"].text } }

    func load() async {
        do {
            d = try await model.api.request("GET", "/users")
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
struct UserEditor: View {
    let user: JSON
    let services: [JSON]
    var onChange: (JSON) -> Void
    @ViewEnvironment(AppModel.self) private var model
    @ViewEnvironment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var password = ""
    @ViewState private var access = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit \(user["username"].text)").font(.title2.bold())
            Form {
                HStack {
                    TextField("Username", text: $name)
                    AsyncButton(title: "Rename") { try await patch(["username": name]) }.disabled(name == user["username"].text)
                }
                HStack {
                    SecureField("New password (12+ characters)", text: $password)
                    AsyncButton(title: "Reset password") { try await patch(["password": password]); password = "" }
                        .disabled(password.count < 12)
                }
                Section("Access") {
                    ForEach(Array(services.enumerated()), id: \.offset) { _, s in
                        let key = s["key"].text
                        Toggle(isOn: Binding(get: { access.contains(key) }, set: { v in
                            if v { access.insert(key) } else { access.remove(key) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(s["name"].text)
                                Text(s["blurb"].text).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        AsyncButton(title: "Save access") { try await patch(["access": Array(access)]) }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                AsyncButton(title: user["disabled"].isTrue ? "Enable account" : "Disable account",
                            role: user["disabled"].isTrue ? nil : .destructive) {
                    try await patch(["disabled": !user["disabled"].isTrue])
                    dismiss()
                }
                AsyncButton(title: "Delete account", role: .destructive, confirm: "Delete \(user["username"].text) for good?") {
                    let j = try await model.api.request("DELETE", "/users/\(user["id"].text)")
                    onChange(j)
                    model.flash("Deleted.")
                    dismiss()
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .macFrame(width: 520)
        .onAppear {
            name = user["username"].text
            access = Set(user["access"].array.map(\.text))
        }
    }

    func patch(_ body: [String: Any]) async throws {
        let j = try await model.api.request("PATCH", "/users/\(user["id"].text)", json: body)
        onChange(j)
        model.flash("Saved.")
    }
}
