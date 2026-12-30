import SwiftUI
import WatchKit
import WatchSessionKit
#if DEBUG && targetEnvironment(simulator)
import SimulatorWatchRelay
#endif

final class AppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        #if DEBUG && targetEnvironment(simulator)
        SimulatorWatchRelay.install { $0["path"] as? String }
        #endif
        DemoModel.shared.start()
    }
}

@main
struct WatchApp: App {
    @WKApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene { WindowGroup { DemoView() } }
}
