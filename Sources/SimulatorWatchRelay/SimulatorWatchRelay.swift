#if DEBUG && targetEnvironment(simulator) && (os(iOS) || os(watchOS))
import Foundation
import WatchSessionKit

public enum SimulatorWatchRelay {
    public static func install(pathExtractor: (([String: Any]) -> String?)? = nil) {
        let environment = ProcessInfo.processInfo.environment
        guard !Bundle.main.bundlePath.hasSuffix(".appex"), environment["SIM_RELAY_DISABLE"] != "1",
              !ProcessInfo.processInfo.arguments.contains("-SIM_RELAY_DISABLE"),
              environment["SIMULATOR_UDID"] != nil else { return }
        SimulatorWatchSession.shared.pathExtractor = pathExtractor
        WatchSession.install(SimulatorWatchSession.shared)
    }

    #if os(iOS)
    public static func handleBackgroundURLSession(_ identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        WakeRequests.handle(identifier, completionHandler)
    }

    public static func launchWatchApp() { SimulatorWatchSession.shared.launchPeer() }
    #endif
}
#endif
