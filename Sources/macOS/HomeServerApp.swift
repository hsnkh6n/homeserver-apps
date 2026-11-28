import AppKit
import SwiftUI

@main
struct HomeServerApp: App {
    @ViewState private var model = AppModel()
    @AppDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--self-test") {
            print(DeviceKeys.selfTest())
            exit(0)
        }
    }

    var body: some Scene {
        WindowGroup("Home Server", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 640)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .sidebar) {
                ForEach(Array(Pane.allCases.enumerated()), id: \.element) { i, s in
                    if i < 9 {
                        Button(s.title) { model.selection = s }
                            .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                            .disabled(!model.visible(s))
                    }
                }
            }
        }

        Settings {
            AppSettingsView()
                .environment(model)
                .frame(width: 560)
        }

        MenuBarExtra {
            MenuBarStatus()
                .environment(model)
        } label: {
            Image(systemName: "server.rack")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as a normal app when launched from a bare binary (swift run).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
