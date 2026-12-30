#if os(iOS) || os(watchOS)
import Foundation
import WatchConnectivity

public final class SystemWatchSession: NSObject, WatchSessionProtocol {
    public static let shared = SystemWatchSession()

    private let session = WCSession.default
    private let userInfoTransfers = NSMapTable<WCSessionUserInfoTransfer, WatchUserInfoTransfer>.weakToStrongObjects()
    private let fileTransfers = NSMapTable<WCSessionFileTransfer, WatchFileTransfer>.weakToStrongObjects()
    private let lock = NSLock()

    public weak var delegate: WatchSessionDelegate? {
        didSet { session.delegate = delegate == nil ? nil : self }
    }

    public var activationState: WCSessionActivationState { session.activationState }
    public var isReachable: Bool { session.isReachable }
    public var hasContentPending: Bool { session.hasContentPending }
    public var applicationContext: [String: Any] { session.applicationContext }
    public var receivedApplicationContext: [String: Any] { session.receivedApplicationContext }
    public var outstandingUserInfoTransfers: [WatchUserInfoTransfer] { session.outstandingUserInfoTransfers.map(wrap) }
    public var outstandingFileTransfers: [WatchFileTransfer] { session.outstandingFileTransfers.map(wrap) }

    #if os(iOS)
    public var isPaired: Bool { session.isPaired }
    public var isWatchAppInstalled: Bool { session.isWatchAppInstalled }
    public var isComplicationEnabled: Bool { session.isComplicationEnabled }
    public var remainingComplicationUserInfoTransfers: Int { session.remainingComplicationUserInfoTransfers }
    public var watchDirectoryURL: URL? { session.watchDirectoryURL }
    public func transferCurrentComplicationUserInfo(_ userInfo: [String: Any]) -> WatchUserInfoTransfer {
        wrap(session.transferCurrentComplicationUserInfo(userInfo), userInfo: userInfo, complication: true)
    }
    #else
    public var isCompanionAppInstalled: Bool { session.isCompanionAppInstalled }
    public var iOSDeviceNeedsUnlockAfterRebootForReachability: Bool { session.iOSDeviceNeedsUnlockAfterRebootForReachability }
    #endif

    public func activate() { session.activate() }

    public func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?, errorHandler: ((Error) -> Void)?) {
        session.sendMessage(message, replyHandler: replyHandler, errorHandler: errorHandler)
    }

    public func sendMessageData(_ data: Data, replyHandler: ((Data) -> Void)?, errorHandler: ((Error) -> Void)?) {
        session.sendMessageData(data, replyHandler: replyHandler, errorHandler: errorHandler)
    }

    public func updateApplicationContext(_ applicationContext: [String: Any]) throws {
        try session.updateApplicationContext(applicationContext)
    }

    public func transferUserInfo(_ userInfo: [String: Any]) -> WatchUserInfoTransfer {
        wrap(session.transferUserInfo(userInfo), userInfo: userInfo, complication: false)
    }

    public func transferFile(_ file: URL, metadata: [String: Any]?) -> WatchFileTransfer {
        wrap(session.transferFile(file, metadata: metadata), file: WatchFile(fileURL: file, metadata: metadata))
    }

    private func wrap(_ transfer: WCSessionUserInfoTransfer) -> WatchUserInfoTransfer {
        #if os(iOS)
        let complication = transfer.isCurrentComplicationInfo
        #else
        let complication = false
        #endif
        return wrap(transfer, userInfo: transfer.userInfo, complication: complication)
    }

    // WCSession fills in a new transfer asynchronously, so its properties are still empty when the transfer call returns.
    private func wrap(_ transfer: WCSessionUserInfoTransfer, userInfo: [String: Any], complication: Bool) -> WatchUserInfoTransfer {
        lock.withLock {
            if let known = userInfoTransfers.object(forKey: transfer) { return known }
            let wrapped = WatchUserInfoTransfer(userInfo: userInfo, isCurrentComplicationInfo: complication,
                                                isTransferring: { [weak transfer] in transfer?.isTransferring ?? false },
                                                cancel: { [weak transfer] in transfer?.cancel() })
            userInfoTransfers.setObject(wrapped, forKey: transfer)
            return wrapped
        }
    }

    private func wrap(_ transfer: WCSessionFileTransfer) -> WatchFileTransfer {
        wrap(transfer, file: WatchFile(fileURL: transfer.file.fileURL, metadata: transfer.file.metadata))
    }

    private func wrap(_ transfer: WCSessionFileTransfer, file: WatchFile) -> WatchFileTransfer {
        lock.withLock {
            if let known = fileTransfers.object(forKey: transfer) { return known }
            let wrapped = WatchFileTransfer(file: file,
                                            progress: transfer.progress,
                                            isTransferring: { [weak transfer] in transfer?.isTransferring ?? false },
                                            cancel: { [weak transfer] in transfer?.cancel() })
            fileTransfers.setObject(wrapped, forKey: transfer)
            return wrapped
        }
    }
}

extension SystemWatchSession: WCSessionDelegate {
    public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        delegate?.session(self, activationDidCompleteWith: activationState, error: error)
    }

    public func sessionReachabilityDidChange(_ session: WCSession) { delegate?.sessionReachabilityDidChange(self) }

    public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        delegate?.session(self, didReceiveMessage: message)
    }

    public func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        delegate?.session(self, didReceiveMessage: message, replyHandler: replyHandler)
    }

    public func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        delegate?.session(self, didReceiveMessageData: messageData)
    }

    public func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        delegate?.session(self, didReceiveMessageData: messageData, replyHandler: replyHandler)
    }

    public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        delegate?.session(self, didReceiveApplicationContext: applicationContext)
    }

    public func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        delegate?.session(self, didReceiveUserInfo: userInfo)
    }

    public func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        delegate?.session(self, didFinish: wrap(userInfoTransfer), error: error)
    }

    public func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        delegate?.session(self, didFinish: wrap(fileTransfer), error: error)
    }

    public func session(_ session: WCSession, didReceive file: WCSessionFile) {
        delegate?.session(self, didReceive: WatchFile(fileURL: file.fileURL, metadata: file.metadata))
    }

    #if os(iOS)
    public func sessionDidBecomeInactive(_ session: WCSession) { delegate?.sessionDidBecomeInactive(self) }
    public func sessionDidDeactivate(_ session: WCSession) { delegate?.sessionDidDeactivate(self) }
    public func sessionWatchStateDidChange(_ session: WCSession) { delegate?.sessionWatchStateDidChange(self) }
    #else
    public func sessionCompanionAppInstalledDidChange(_ session: WCSession) { delegate?.sessionCompanionAppInstalledDidChange(self) }
    #endif
}
#endif
