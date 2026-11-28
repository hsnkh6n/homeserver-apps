import SwiftUI

extension View {
    /// Run `action` now and then every `seconds` while the view is on screen.
    func poll(every seconds: Double, _ action: @escaping () async -> Void) -> some View {
        task {
            while !Task.isCancelled {
                await action()
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }
}

func levelColor(_ level: String) -> Color {
    switch level.lowercased() {
    case "ok", "good", "green", "up", "healthy", "low": return .green
    case "warn", "warning", "yellow", "amber", "medium", "attention": return .orange
    case "bad", "danger", "red", "crit", "critical", "error", "down", "high", "full": return .red
    default: return .secondary
    }
}

@MainActor
struct Card<Content: View>: View {
    var title: String
    var icon: String? = nil
    var trailing: AnyView? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if let icon { Image(systemName: icon).foregroundStyle(.tint) }
                Text(title).font(.headline)
                Spacer()
                if let trailing { trailing }
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
    }
}

@MainActor
struct Meter: View {
    var title: String
    var value: String
    var pct: Double
    var sub: String = ""
    var level: String = "ok"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.title3.monospacedDigit().weight(.semibold))
            }
            ProgressView(value: min(max(pct, 0), 100), total: 100)
                .tint(levelColor(level))
            if !sub.isEmpty { Text(sub).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

@MainActor
struct KV: View {
    var key: String
    var value: String
    var color: Color = .primary

    init(_ key: String, _ value: String, color: Color = .primary) {
        self.key = key
        self.value = value
        self.color = color
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(key).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).foregroundStyle(color).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.callout)
    }
}

@MainActor
struct Pill: View {
    var text: String
    var color: Color = .secondary
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

@MainActor
struct ErrorLine: View {
    var text: String?
    var body: some View {
        if let text, !text.isEmpty {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red).font(.callout)
        }
    }
}

/// A scrolling page with a title and a refresh button.
@MainActor
struct Page<Content: View>: View {
    var title: String
    var subtitle: String = ""
    var refresh: (() async -> Void)? = nil
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(title)
        .subtitle(subtitle)
        .toolbar {
            if let refresh {
                ToolbarItem {
                    Button { Task { await refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r", modifiers: .command)
                }
            }
        }
    }
}

/// Shows any JSON as an expandable tree — for the parts of the panel that
/// don't have their own native screen yet, so nothing the server says is
/// out of reach.
@MainActor
struct JSONTree: View {
    var json: JSON
    var label: String = "Details"

    var body: some View {
        DisclosureGroup(label) {
            node(json).padding(.leading, 4)
        }
    }

    func node(_ j: JSON) -> AnyView {
        switch j {
        case .object(let d):
            return AnyView(VStack(alignment: .leading, spacing: 3) {
                ForEach(d.keys.sorted(), id: \.self) { k in
                    let v = d[k]!
                    switch v {
                    case .object, .array:
                        DisclosureGroup(k) { node(v).padding(.leading, 8) }
                    default:
                        KV(k, v.string ?? "—")
                    }
                }
            })
        case .array(let a):
            return AnyView(VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(a.enumerated()), id: \.offset) { i, v in
                    switch v {
                    case .object, .array:
                        DisclosureGroup("\(i)") { node(v).padding(.leading, 8) }
                    default:
                        Text(v.string ?? "—").font(.callout).textSelection(.enabled)
                    }
                }
            })
        default:
            return AnyView(Text(j.string ?? "—").font(.callout).textSelection(.enabled))
        }
    }
}

/// A button that runs async work, shows a spinner, and reports errors.
@MainActor
struct AsyncButton: View {
    var title: String
    var icon: String? = nil
    var role: ButtonRole? = nil
    var confirm: String? = nil
    var action: () async throws -> Void
    @ViewEnvironment(AppModel.self) private var model
    @ViewState private var busy = false
    @ViewState private var asking = false

    var body: some View {
        Button(role: role) {
            if confirm != nil { asking = true } else { go() }
        } label: {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small) }
                if let icon { Label(title, systemImage: icon) } else { Text(title) }
            }
        }
        .disabled(busy)
        .confirmationDialog(confirm ?? "", isPresented: $asking) {
            Button(title, role: role) { go() }
        }
    }

    func go() {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await action() } catch { model.flash(error.localizedDescription, error: true) }
        }
    }
}
