import BackgroundTasks
import SwiftUI
import UIKit

/// Home Server for iPhone and iPad: the same screens as the Mac app, in a
/// split view that becomes a list on iPhone.
@main
struct HomeServerPhoneApp: App {
    @ViewState private var model: AppModel
    @AppDelegateAdaptor(PhoneAppDelegate.self) private var delegate
    @ViewEnvironment(\.scenePhase) private var phase

    init() {
        let m = AppModel()
        _model = ViewState(initialValue: m)
        // Also reachable from a background refresh, which may run with no
        // window on screen.
        PhoneAppDelegate.model = m
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
        .onChange(of: phase) { _, p in
            // iOS suspends the app in the background: ask to be woken now
            // and then to look for new server notifications.
            if p == .background { BackgroundRefresh.schedule() }
        }
    }
}

final class PhoneAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var model: AppModel?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundRefresh.register()
        return true
    }
}

/// A short background run (iOS decides when, typically every 15 minutes to
/// a few hours) that checks the server for notifications. Nothing goes
/// through Apple's push service, so while the app is suspended this is the
/// best iOS allows; when it's open, notifications arrive within 20 seconds.
enum BackgroundRefresh {
    static let id = "com.hsnk.homeserver.ios.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            schedule()
            let work = Task { @MainActor in
                if let m = PhoneAppDelegate.model, m.paired, m.notifier.enabledHere {
                    await m.notifier.check(m.api)
                }
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: id)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }
}
