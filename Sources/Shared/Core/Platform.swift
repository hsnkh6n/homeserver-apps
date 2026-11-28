import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import LocalAuthentication
#endif
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// The few things that differ between the Mac and iPhone/iPad apps, behind
// one interface, so the screens themselves are shared.

#if os(macOS)
typealias PlatformImage = NSImage
#else
typealias PlatformImage = UIImage
#endif

extension Image {
    init(platformImage img: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: img)
        #else
        self.init(uiImage: img)
        #endif
    }
}

/// Thrown when the person closes a save/open dialog: callers treat it as
/// "nothing happened" (AppModel.run shows no error for it).
struct UserCancelled: Error {}

enum Platform {
    #if os(macOS)
    static let isMac = true
    static let name = "macOS"
    /// "Mac" / "iPhone" / "iPad", for "this Mac", "Sign out of this iPhone".
    static let noun = "Mac"
    static let biometry = "Touch ID"
    @MainActor static var deviceName: String { Host.current().localizedName ?? "Mac" }
    #else
    static let isMac = false
    /// From the hardware model, so it can be read from any thread.
    static let isPad: Bool = {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim.hasPrefix("iPad") }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &buf, &size, nil, 0)
        return String(cString: buf).hasPrefix("iPad")
    }()
    static let name = isPad ? "iPadOS" : "iOS"
    static let noun = isPad ? "iPad" : "iPhone"
    static let biometry: String = LAContextShim.biometryName() ?? "Face ID"
    @MainActor static var deviceName: String { UIDevice.current.name }
    #endif

    @MainActor static func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }

    @MainActor static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// Bring the app to the front (macOS; iOS apps are in front when tapped).
    @MainActor static func activate() {
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        #endif
    }

    /// Show a local folder (the Cloud folder) in Finder / the Files app.
    @MainActor static func reveal(_ folder: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(folder)
        #else
        // shareddocuments:// opens the Files app at that folder.
        var c = URLComponents(url: folder, resolvingAgainstBaseURL: false)
        c?.scheme = "shareddocuments"
        if let u = c?.url { UIApplication.shared.open(u) }
        #endif
    }

    @MainActor static func openNotificationSettings() {
        #if os(macOS)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
        #else
        if let u = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(u) }
        #endif
    }

    /// Save something the server sends. `write` downloads into the URL it
    /// is given. Mac: a save panel picks where. iPhone: downloaded to a
    /// temporary file first, then the share sheet ("Save to Files", AirDrop…).
    @MainActor static func save(name: String, write: (URL) async throws -> Void) async throws {
        #if os(macOS)
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard p.runModal() == .OK, let url = p.url else { throw UserCancelled() }
        try await write(url)
        #else
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name.isEmpty ? "download" : name)
        try? FileManager.default.removeItem(at: url)
        try await write(url)
        await IOSPresenter.share([url])
        #endif
    }

    /// Pick files to read (copies on iOS, so they stay readable).
    @MainActor static func pickFiles(types: [UTType] = [.item], multiple: Bool = false, folders: Bool = false,
                          prompt: String = "Choose") async -> [URL] {
        #if os(macOS)
        let p = NSOpenPanel()
        p.allowsMultipleSelection = multiple
        p.canChooseFiles = true
        p.canChooseDirectories = folders
        p.allowedContentTypes = types
        p.prompt = prompt
        guard p.runModal() == .OK else { return [] }
        return p.urls
        #else
        return await IOSPresenter.pick(types: types, multiple: multiple)
        #endif
    }

    /// A yes/no question; true for the confirming button.
    @MainActor static func confirm(_ title: String, _ message: String, button: String, destructive: Bool = true) async -> Bool {
        #if os(macOS)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        if destructive { a.alertStyle = .critical }
        return a.runModal() == .alertFirstButtonReturn
        #else
        return await IOSPresenter.confirm(title, message, button: button, destructive: destructive)
        #endif
    }
}

// ------------------------------------------------------------------ styles

extension View {
    /// A text-like button (macOS .link; iOS borderless).
    @ViewBuilder func linkButton() -> some View {
        #if os(macOS)
        self.buttonStyle(.link)
        #else
        self.buttonStyle(.borderless)
        #endif
    }

    @ViewBuilder func checkboxToggle() -> some View {
        #if os(macOS)
        self.toggleStyle(.checkbox)
        #else
        self
        #endif
    }

    @ViewBuilder func borderlessMenu() -> some View {
        #if os(macOS)
        self.menuStyle(.borderlessButton)
        #else
        self
        #endif
    }

    @ViewBuilder func subtitle(_ s: String) -> some View {
        #if os(macOS)
        self.navigationSubtitle(s)
        #else
        self
        #endif
    }

    @ViewBuilder func columnsForm() -> some View {
        #if os(macOS)
        self.formStyle(.columns)
        #else
        self.formStyle(.grouped)
        #endif
    }

    /// Fixed sheet sizes make sense on a Mac only.
    @ViewBuilder func macFrame(width: CGFloat? = nil, minWidth: CGFloat? = nil, minHeight: CGFloat? = nil) -> some View {
        #if os(macOS)
        self.frame(minWidth: minWidth ?? width, idealWidth: width, maxWidth: width, minHeight: minHeight)
        #else
        self
        #endif
    }
}

extension Color {
    /// (r, g, b) in 0…1, sRGB.
    var rgb: (Double, Double, Double) {
        #if os(macOS)
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .white
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        #else
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
        #endif
    }
}

/// The app's connection settings: the Settings window (⌘,) on a Mac, a
/// sheet on iPhone.
struct ConnectionSettingsLink: View {
    var title = "Connection settings…"
    @ViewState private var show = false
    @ViewEnvironment(AppModel.self) private var model

    var body: some View {
        #if os(macOS)
        SettingsLink { Text(title) }
        #else
        Button(title) { show = true }
            .sheet(isPresented: $show) {
                NavigationStack {
                    AppSettingsView()
                        .navigationTitle("Connection")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { show = false } } }
                }
                .environment(model)
            }
        #endif
    }
}

#if os(iOS)
enum LAContextShim {
    static func biometryName() -> String? {
        let c = LAContext()
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch c.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return nil
        }
    }
}

/// UIKit pieces SwiftUI has no async form of, shown over the front window.
@MainActor
enum IOSPresenter {
    static var top: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let win = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var vc = win?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }

    static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    static func share(_ urls: [URL]) async {
        guard let top else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let vc = UIActivityViewController(activityItems: urls, applicationActivities: nil)
            vc.completionWithItemsHandler = { _, _, _, _ in cont.resume() }
            if let pop = vc.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            top.present(vc, animated: true)
        }
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        var done: (([URL]) -> Void)?
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            done?(urls); done = nil
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done?([]); done = nil }
    }
    private static var pickerDelegate: PickerDelegate?

    static func pick(types: [UTType], multiple: Bool) async -> [URL] {
        guard let top else { return [] }
        return await withCheckedContinuation { cont in
            let d = PickerDelegate()
            d.done = { urls in
                pickerDelegate = nil
                cont.resume(returning: urls)
            }
            pickerDelegate = d
            let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            vc.allowsMultipleSelection = multiple
            vc.delegate = d
            top.present(vc, animated: true)
        }
    }

    static func confirm(_ title: String, _ message: String, button: String, destructive: Bool) async -> Bool {
        guard let top else { return false }
        return await withCheckedContinuation { cont in
            let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in cont.resume(returning: false) })
            a.addAction(UIAlertAction(title: button, style: destructive ? .destructive : .default) { _ in
                cont.resume(returning: true)
            })
            top.present(a, animated: true)
        }
    }
}
#endif
