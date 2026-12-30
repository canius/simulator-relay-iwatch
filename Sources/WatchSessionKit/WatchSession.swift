#if os(iOS) || os(watchOS)
import Foundation
import WatchConnectivity

public enum WatchSession {
    private static let lock = NSLock()
    private static var installed: WatchSessionProtocol?

    public static var `default`: WatchSessionProtocol {
        lock.withLock {
            if let installed { return installed }
            let session = SystemWatchSession.shared
            installed = session
            return session
        }
    }

    public static func install(_ session: WatchSessionProtocol) {
        lock.withLock {
            precondition(installed == nil || installed === session, "install must run before WatchSession.default is first used")
            installed = session
        }
    }

    public static var isSupported: Bool { WCSession.isSupported() }
}

public protocol WatchSessionProtocol: AnyObject {
    var delegate: WatchSessionDelegate? { get set }
    var activationState: WCSessionActivationState { get }
    var isReachable: Bool { get }
    var hasContentPending: Bool { get }
    var applicationContext: [String: Any] { get }
    var receivedApplicationContext: [String: Any] { get }
    var outstandingUserInfoTransfers: [WatchUserInfoTransfer] { get }
    var outstandingFileTransfers: [WatchFileTransfer] { get }

    #if os(iOS)
    var isPaired: Bool { get }
    var isWatchAppInstalled: Bool { get }
    var isComplicationEnabled: Bool { get }
    var remainingComplicationUserInfoTransfers: Int { get }
    var watchDirectoryURL: URL? { get }
    @discardableResult func transferCurrentComplicationUserInfo(_ userInfo: [String: Any]) -> WatchUserInfoTransfer
    #else
    var isCompanionAppInstalled: Bool { get }
    var iOSDeviceNeedsUnlockAfterRebootForReachability: Bool { get }
    #endif

    func activate()
    func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?, errorHandler: ((Error) -> Void)?)
    func sendMessageData(_ data: Data, replyHandler: ((Data) -> Void)?, errorHandler: ((Error) -> Void)?)
    func updateApplicationContext(_ applicationContext: [String: Any]) throws
    @discardableResult func transferUserInfo(_ userInfo: [String: Any]) -> WatchUserInfoTransfer
    @discardableResult func transferFile(_ file: URL, metadata: [String: Any]?) -> WatchFileTransfer
}

public protocol WatchSessionDelegate: AnyObject {
    func session(_ session: WatchSessionProtocol, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?)
    func sessionReachabilityDidChange(_ session: WatchSessionProtocol)
    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any])
    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void)
    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data)
    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void)
    func session(_ session: WatchSessionProtocol, didReceiveApplicationContext applicationContext: [String: Any])
    func session(_ session: WatchSessionProtocol, didReceiveUserInfo userInfo: [String: Any])
    func session(_ session: WatchSessionProtocol, didFinish userInfoTransfer: WatchUserInfoTransfer, error: Error?)
    func session(_ session: WatchSessionProtocol, didFinish fileTransfer: WatchFileTransfer, error: Error?)
    func session(_ session: WatchSessionProtocol, didReceive file: WatchFile)
    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WatchSessionProtocol)
    func sessionDidDeactivate(_ session: WatchSessionProtocol)
    func sessionWatchStateDidChange(_ session: WatchSessionProtocol)
    #else
    func sessionCompanionAppInstalledDidChange(_ session: WatchSessionProtocol)
    #endif
}

public extension WatchSessionDelegate {
    func sessionReachabilityDidChange(_ session: WatchSessionProtocol) {}
    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any]) {}
    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {}
    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data) {}
    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {}
    func session(_ session: WatchSessionProtocol, didReceiveApplicationContext applicationContext: [String: Any]) {}
    func session(_ session: WatchSessionProtocol, didReceiveUserInfo userInfo: [String: Any]) {}
    func session(_ session: WatchSessionProtocol, didFinish userInfoTransfer: WatchUserInfoTransfer, error: Error?) {}
    func session(_ session: WatchSessionProtocol, didFinish fileTransfer: WatchFileTransfer, error: Error?) {}
    func session(_ session: WatchSessionProtocol, didReceive file: WatchFile) {}
    #if os(iOS)
    func sessionWatchStateDidChange(_ session: WatchSessionProtocol) {}
    #else
    func sessionCompanionAppInstalledDidChange(_ session: WatchSessionProtocol) {}
    #endif
}

public struct WatchFile {
    public let fileURL: URL
    public let metadata: [String: Any]?

    public init(fileURL: URL, metadata: [String: Any]?) {
        self.fileURL = fileURL
        self.metadata = metadata
    }
}

public final class WatchUserInfoTransfer {
    public let userInfo: [String: Any]
    public let isCurrentComplicationInfo: Bool
    private let transferring: () -> Bool
    private let onCancel: () -> Void

    public var isTransferring: Bool { transferring() }
    public func cancel() { onCancel() }

    public init(userInfo: [String: Any], isCurrentComplicationInfo: Bool = false,
                isTransferring: @escaping () -> Bool, cancel: @escaping () -> Void) {
        self.userInfo = userInfo
        self.isCurrentComplicationInfo = isCurrentComplicationInfo
        transferring = isTransferring
        onCancel = cancel
    }
}

public final class WatchFileTransfer {
    public let file: WatchFile
    public let progress: Progress
    private let transferring: () -> Bool
    private let onCancel: () -> Void

    public var isTransferring: Bool { transferring() }
    public func cancel() { onCancel() }

    public init(file: WatchFile, progress: Progress, isTransferring: @escaping () -> Bool, cancel: @escaping () -> Void) {
        self.file = file
        self.progress = progress
        transferring = isTransferring
        onCancel = cancel
    }
}
#endif
