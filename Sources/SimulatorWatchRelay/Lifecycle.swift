#if DEBUG && targetEnvironment(simulator) && (os(iOS) || os(watchOS))
import Foundation
#if os(iOS)
import UIKit
#else
import WatchKit
#endif

final class Lifecycle {
    private var observers: [NSObjectProtocol] = []

    init(change: @escaping (_ foreground: Bool) -> Void) {
        #if os(iOS)
        let events: [(Notification.Name, Bool)] = [
            (UIApplication.willEnterForegroundNotification, true), (UIApplication.didBecomeActiveNotification, true),
            (UIApplication.didEnterBackgroundNotification, false),
        ]
        #else
        let events: [(Notification.Name, Bool)] = [
            (WKApplication.willEnterForegroundNotification, true), (WKApplication.didBecomeActiveNotification, true),
            (WKApplication.didEnterBackgroundNotification, false),
        ]
        #endif
        for (name, foreground) in events {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in change(foreground) })
        }
        DispatchQueue.main.async {
            #if os(iOS)
            if UIApplication.shared.applicationState != .background { change(true) }
            #else
            if WKApplication.shared().applicationState != .background { change(true) }
            #endif
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}
#endif
