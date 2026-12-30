import SwiftUI
import WatchSessionKit
#if DEBUG && targetEnvironment(simulator)
import SimulatorWatchRelay
#endif

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        SimulatorWatchRelay.install { $0["path"] as? String }
        #endif
        DemoModel.shared.start()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorWatchRelay.handleBackgroundURLSession(identifier, completionHandler: completionHandler) { return }
        #endif
        completionHandler()
    }
}

@main
struct PhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene { WindowGroup { DemoView() } }
}
