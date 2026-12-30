#if DEBUG && targetEnvironment(simulator) && (os(iOS) || os(watchOS))
import Foundation
import os
import SimRelayWire
import WatchConnectivity
import WatchSessionKit
#if os(iOS)
import UIKit
#endif

public final class SimulatorWatchSession: WatchSessionProtocol {
    static let shared = SimulatorWatchSession()

    private enum Channel { case idle, probing, relay, system, stopped }

    private struct PendingMessage {
        var reply: ((Frame) -> Void)?
        var error: ((Error) -> Void)?
    }

    private final class Outgoing {
        let id: String
        let header: FrameHeader
        let payload: Data
        var accepted = false
        var userInfo: WatchUserInfoTransfer?
        var file: WatchFileTransfer?

        init(id: String, header: FrameHeader, payload: Data) {
            self.id = id
            self.header = header
            self.payload = payload
        }
    }

    private struct Incoming {
        var url: URL
        var handle: FileHandle
        var metadata: [String: Any]?
    }

    private let logger = Logger(subsystem: "dev.simrelay", category: "session")
    private let queue = DispatchQueue(label: "dev.simrelay.session")
    private let delegateQueue = DispatchQueue(label: "dev.simrelay.delegate")
    private let system = SystemWatchSession.shared
    private let storage = RelayStorage()
    private let instanceId = UUID().uuidString
    private let udid = ProcessInfo.processInfo.environment["SIMULATOR_UDID"] ?? ""
    private let port = ProcessInfo.processInfo.environment[RelayWire.portEnvironmentKey].flatMap(UInt16.init) ?? RelayWire.defaultPort
    private lazy var forwarder = SystemForwarder(owner: self)
    private var lifecycle: Lifecycle?

    private weak var _delegate: WatchSessionDelegate?
    private var channel = Channel.idle
    private var activation = WCSessionActivationState.notActivated
    private var reachable = false
    private var paired = false
    private var sentContext: [String: Any] = [:]
    private var sentContextFrame: Frame?
    private var receivedContext: [String: Any] = [:]
    private var connection: RelayConnection?
    private var connected = false
    private var generation = 0
    private var retryDelay = 0.1
    private var probeDeadline = Date.distantFuture
    private var pending: [String: PendingMessage] = [:]
    private var outgoing: [Outgoing] = []
    private var incoming: [String: Incoming] = [:]
    private var delivering: Set<String> = []
    private var seen: [String] = []
    private var openReplies: Set<String> = []
    private var foreground = false
    private var ticks = 0
    private var lastTick = Date()
    private var backgroundSince = Date()
    private var leaving = false
    private var lastActivity = Date()
    var pathExtractor: (([String: Any]) -> String?)?

    #if os(iOS)
    private var wakeRequests: WakeRequests?
    private var wakeStarted: Date?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    private init() {}

    // MARK: - Properties

    private var usesSystem: Bool { queue.sync { channel == .system } }

    public var delegate: WatchSessionDelegate? {
        get { queue.sync { _delegate } }
        set { queue.sync { _delegate = newValue } }
    }

    public var activationState: WCSessionActivationState { usesSystem ? system.activationState : queue.sync { activation } }
    public var isReachable: Bool { usesSystem ? system.isReachable : queue.sync { reachable } }
    public var hasContentPending: Bool { usesSystem ? system.hasContentPending : queue.sync { !delivering.isEmpty || !incoming.isEmpty } }
    public var applicationContext: [String: Any] { usesSystem ? system.applicationContext : queue.sync { sentContext } }
    public var receivedApplicationContext: [String: Any] { usesSystem ? system.receivedApplicationContext : queue.sync { receivedContext } }

    public var outstandingUserInfoTransfers: [WatchUserInfoTransfer] {
        usesSystem ? system.outstandingUserInfoTransfers : queue.sync { outgoing.compactMap(\.userInfo) }
    }

    public var outstandingFileTransfers: [WatchFileTransfer] {
        usesSystem ? system.outstandingFileTransfers : queue.sync { outgoing.compactMap(\.file) }
    }

    #if os(iOS)
    public var isPaired: Bool { usesSystem ? system.isPaired : queue.sync { paired } }
    public var isWatchAppInstalled: Bool { usesSystem ? system.isWatchAppInstalled : queue.sync { paired } }
    public var isComplicationEnabled: Bool { usesSystem ? system.isComplicationEnabled : false }
    public var remainingComplicationUserInfoTransfers: Int { usesSystem ? system.remainingComplicationUserInfoTransfers : 0 }

    public var watchDirectoryURL: URL? {
        if usesSystem { return system.watchDirectoryURL }
        logger.warning("watchDirectoryURL is not simulated by the relay")
        return nil
    }

    public func transferCurrentComplicationUserInfo(_ userInfo: [String: Any]) -> WatchUserInfoTransfer {
        if usesSystem { return system.transferCurrentComplicationUserInfo(userInfo) }
        logger.warning("complication transfers are not simulated by the relay; sending as regular user info")
        return transferUserInfo(userInfo)
    }
    #else
    public var isCompanionAppInstalled: Bool { usesSystem ? system.isCompanionAppInstalled : queue.sync { paired } }
    public var iOSDeviceNeedsUnlockAfterRebootForReachability: Bool { usesSystem ? system.iOSDeviceNeedsUnlockAfterRebootForReachability : false }
    #endif

    // MARK: - Activation

    public func activate() {
        queue.async { [self] in
            switch channel {
            case .idle, .stopped:
                channel = .probing
                probeDeadline = Date().addingTimeInterval(30)
                if lifecycle == nil {
                    lifecycle = Lifecycle { [weak self] foreground in self?.queue.async { self?.foregroundChanged(foreground) } }
                }
                connect()
            case .system:
                system.activate()
            case .relay:
                notify { $0.session($1, activationDidCompleteWith: .activated, error: nil) }
            case .probing:
                break
            }
        }
    }

    private func connect() {
        generation += 1
        let current = generation
        connected = false
        let connection = RelayConnection(port: port, queue: queue) { [weak self] event in
            guard let self, self.generation == current else { return }
            self.handle(event)
        }
        self.connection = connection
        connection.start()
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.generation == current, !self.connected else { return }
            connection.cancel()
            self.retry()
        }
    }

    private func handle(_ event: RelayConnectionEvent) {
        switch event {
        case .ready:
            #if os(iOS)
            let role = DeviceRole.phone
            #else
            let role = DeviceRole.watch
            #endif
            let bundleId = Bundle.main.bundleIdentifier ?? ""
            let companion = Bundle.main.object(forInfoDictionaryKey: "WKCompanionAppBundleIdentifier") as? String ?? bundleId
            send(FrameHeader(.hello).with {
                $0.hello = Hello(udid: udid, role: role, bundleId: bundleId, companionBundleId: companion, instanceId: instanceId,
                                 installId: storage.installId, debuggerAttached: isDebuggerAttached(), pid: getpid())
            })
        case .frame(let frame):
            receive(frame)
        case .refused where channel == .probing:
            fallBack("relay is not running")
        case .foreignService where channel == .probing:
            fallBack("port \(port) is used by another service")
        case .refused, .foreignService, .closed:
            retry()
        }
    }

    private func fallBack(_ reason: String) {
        logger.notice("using WCSession: \(reason, privacy: .public)")
        channel = .system
        connection = nil
        system.delegate = forwarder
        system.activate()
    }

    private func retry() {
        generation += 1
        connection?.cancel()
        connection = nil
        connected = false
        if channel == .probing, Date() > probeDeadline { return stop("relay did not complete the handshake within 30 seconds") }
        guard channel == .probing || channel == .relay else { return }
        dropPeer()
        let current = generation
        queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self, self.generation == current else { return }
            self.connect()
        }
        retryDelay = min(retryDelay * 2, 5)
    }

    private func stop(_ reason: String) {
        logger.error("relay unavailable: \(reason, privacy: .public)")
        let activated = channel == .relay
        generation += 1
        connection?.cancel()
        connection = nil
        connected = false
        channel = .stopped
        dropPeer()
        guard !activated else { return }
        let error = NSError(domain: WCErrorDomain, code: WCError.Code.genericError.rawValue, userInfo: [NSLocalizedDescriptionKey: reason])
        notify { $0.session($1, activationDidCompleteWith: .notActivated, error: error) }
    }

    private func dropPeer() {
        let failed = pending
        pending = [:]
        for message in failed.values {
            fail(message.error, message.reply == nil ? RelayErrorCode.deliveryFailed : RelayErrorCode.messageReplyFailed)
        }
        for item in incoming.values { try? item.handle.close() }
        incoming = [:]
        openReplies = []
        setPeer(reachable: false, paired: paired)
    }

    private func setPeer(reachable newReachable: Bool, paired newPaired: Bool) {
        let stateChanged = paired != newPaired, reachabilityChanged = reachable != newReachable
        paired = newPaired
        reachable = newReachable
        guard activation == .activated else { return }
        #if os(iOS)
        if stateChanged { notify { $0.sessionWatchStateDidChange($1) } }
        #else
        if stateChanged { notify { $0.sessionCompanionAppInstalledDidChange($1) } }
        #endif
        if reachabilityChanged { notify { $0.sessionReachabilityDidChange($1) } }
    }

    private func welcomed(_ frame: Frame) {
        connected = true
        retryDelay = 0.1
        let contexts = WelcomeState.decode(frame.payload)
        if sentContextFrame == nil { sentContext = contexts?.sentContext.map(PayloadCodec.decode) ?? [:] }
        receivedContext = contexts?.receivedContext.map(PayloadCodec.decode) ?? [:]
        channel = .relay
        if activation == .activated {
            setPeer(reachable: frame.header.reachable ?? false, paired: frame.header.paired ?? false)
        } else {
            reachable = frame.header.reachable ?? false
            paired = frame.header.paired ?? false
            activation = .activated
            notify { $0.session($1, activationDidCompleteWith: .activated, error: nil) }
        }
        sendState()
        if let context = sentContextFrame { connection?.send(context); sentContextFrame = nil }
        for item in outgoing where !item.accepted { upload(item) }
        #if os(iOS)
        if wakeRequests == nil {
            wakeRequests = WakeRequests(port: port, udid: udid) { [weak self] in self?.queue.async { self?.beginWakeWindow() } }
        }
        wakeRequests?.replenish()
        #endif
    }

    // MARK: - Lifecycle

    private func foregroundChanged(_ value: Bool) {
        guard value != foreground else { return }
        foreground = value
        #if os(iOS)
        if value {
            endWakeWindow()
        }
        #endif
        ticks += 1
        backgroundSince = Date()
        #if os(watchOS)
        leaving = !value
        #endif
        if connected { sendState() }
    }

    private func sendState() {
        send(stateHeader())
        guard !foreground else { return }
        ticks += 1
        lastTick = Date()
        scheduleTick(ticks)
    }

    private func stateHeader() -> FrameHeader {
        if foreground { return FrameHeader(.state).with { $0.active = true } }
        #if os(iOS)
        let waking = wakeStarted != nil
        #else
        let waking = false
        #endif
        let running = waking || Date().timeIntervalSince(backgroundSince) >= 3
        if running { leaving = false }
        if leaving { return FrameHeader(.state).with { $0.active = true; $0.lease = 0.5 } }
        return FrameHeader(.state).with { $0.active = running; $0.lease = running ? 2.5 : nil }
    }

    private func scheduleTick(_ current: Int) {
        queue.asyncAfter(deadline: .now() + (leaving ? 0.2 : 1)) { [weak self] in
            guard let self, self.ticks == current else { return }
            self.tick(current)
        }
    }

    private func tick(_ current: Int) {
        if Date().timeIntervalSince(lastTick) > (leaving ? 0.5 : 2) {
            backgroundSince = Date()
            leaving = false
        }
        lastTick = Date()
        #if os(iOS)
        if let started = wakeStarted {
            let idle = pending.isEmpty && openReplies.isEmpty && incoming.isEmpty && delivering.isEmpty && Date().timeIntervalSince(lastActivity) > 2.5
            if idle || Date().timeIntervalSince(started) > 25 {
                send(FrameHeader(.state).with { $0.active = false })
                return endWakeWindow()
            }
        }
        #endif
        if connected { send(stateHeader()) }
        scheduleTick(current)
    }

    #if os(iOS)
    private func beginWakeWindow() {
        guard !foreground, wakeStarted == nil else { return }
        wakeStarted = Date()
        lastActivity = Date()
        DispatchQueue.main.async { [self] in
            let task = UIApplication.shared.beginBackgroundTask(withName: "dev.simrelay.wake") { [weak self] in
                self?.queue.async { self?.endWakeWindow() }
            }
            queue.async { self.backgroundTask = task }
        }
        if connected { sendState() }
    }

    private func endWakeWindow() {
        guard wakeStarted != nil else { return }
        wakeStarted = nil
        WakeRequests.finishEvents()
        let task = backgroundTask
        backgroundTask = .invalid
        if task != .invalid { DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) } }
    }
    #endif

    func launchPeer() { queue.async { self.send(FrameHeader(.launchPeer)) } }

    // MARK: - Sending

    public func sendMessage(_ message: [String: Any], replyHandler: (([String: Any]) -> Void)?, errorHandler: ((Error) -> Void)?) {
        if usesSystem { return system.sendMessage(message, replyHandler: replyHandler, errorHandler: errorHandler) }
        submit(.message, path: pathExtractor?(message), payload: { try PayloadCodec.encode(message, as: .message) },
               reply: replyHandler.map { handler in { handler(PayloadCodec.decode($0.payload)) } }, error: errorHandler)
    }

    public func sendMessageData(_ data: Data, replyHandler: ((Data) -> Void)?, errorHandler: ((Error) -> Void)?) {
        if usesSystem { return system.sendMessageData(data, replyHandler: replyHandler, errorHandler: errorHandler) }
        submit(.messageData, path: nil, payload: { try PayloadCodec.checkSize(data.count, as: .messageData); return data },
               reply: replyHandler.map { handler in { handler($0.payload) } }, error: errorHandler)
    }

    private func submit(_ type: PayloadType, path: String?, payload: () throws -> Data,
                        reply: ((Frame) -> Void)?, error: ((Error) -> Void)?) {
        let encoded = Result { try payload() }
        queue.async { [self] in
            guard _delegate != nil else { return fail(error, WCError.Code.sessionMissingDelegate.rawValue) }
            guard activation == .activated else { return fail(error, WCError.Code.sessionNotActivated.rawValue) }
            guard case .success(let data) = encoded else {
                if case .failure(let reason) = encoded { fail(error, Self.code(reason)) }
                return
            }
            guard connected, reachable else {
                return fail(error, paired ? RelayErrorCode.notReachable : WCError.Code.deviceNotPaired.rawValue)
            }
            let id = UUID().uuidString
            pending[id] = PendingMessage(reply: reply, error: error)
            lastActivity = Date()
            send(FrameHeader(.message, id: id, type: type, path: path).with { $0.expectsReply = reply != nil }, data)
        }
    }

    public func updateApplicationContext(_ applicationContext: [String: Any]) throws {
        if usesSystem { return try system.updateApplicationContext(applicationContext) }
        let data: Data
        do { data = try PayloadCodec.encode(applicationContext, as: .context) } catch { throw Self.error(Self.code(error)) }
        let path = pathExtractor?(applicationContext)
        try queue.sync {
            guard _delegate != nil else { throw Self.error(WCError.Code.sessionMissingDelegate.rawValue) }
            guard activation == .activated else { throw Self.error(WCError.Code.sessionNotActivated.rawValue) }
            sentContext = applicationContext
            let frame = Frame(FrameHeader(.context, id: UUID().uuidString, path: path), data)
            if connected { connection?.send(frame) } else { sentContextFrame = frame }
        }
    }

    public func transferUserInfo(_ userInfo: [String: Any]) -> WatchUserInfoTransfer {
        if usesSystem { return system.transferUserInfo(userInfo) }
        let encoded = Result { try PayloadCodec.encode(userInfo, as: .userInfo) }
        let id = UUID().uuidString
        let transfer = makeTransfer(id, userInfo)
        let header = FrameHeader(.userInfo, id: id, type: .userInfo, path: pathExtractor?(userInfo))
        queue.async { [self] in
            if let code = transferProblem(encoded) {
                return notify { $0.session($1, didFinish: transfer, error: Self.error(code)) }
            }
            let item = Outgoing(id: id, header: header, payload: (try? encoded.get()) ?? Data())
            item.userInfo = transfer
            outgoing.append(item)
            upload(item)
        }
        return transfer
    }

    public func transferFile(_ file: URL, metadata: [String: Any]?) -> WatchFileTransfer {
        if usesSystem { return system.transferFile(file, metadata: metadata) }
        let encoded = Result { try metadata.map { try PayloadCodec.encode($0, as: .userInfo) } ?? Data() }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? nil
        let id = UUID().uuidString
        let transfer = makeTransfer(id, file, metadata, size ?? 0)
        var header = FrameHeader(.fileBegin, id: id, type: .file, path: metadata.flatMap { pathExtractor?($0) })
        header.name = file.lastPathComponent
        header.size = size
        queue.async { [self] in
            let problem = transferProblem(encoded)
                ?? (size == nil || !FileManager.default.isReadableFile(atPath: file.path) ? WCError.Code.fileAccessDenied.rawValue : nil)
            if let problem { return notify { $0.session($1, didFinish: transfer, error: Self.error(problem)) } }
            let item = Outgoing(id: id, header: header, payload: (try? encoded.get()) ?? Data())
            item.file = transfer
            outgoing.append(item)
            upload(item)
        }
        return transfer
    }

    private func transferProblem(_ encoded: Result<Data, Error>) -> Int? {
        if _delegate == nil { return WCError.Code.sessionMissingDelegate.rawValue }
        if activation != .activated { return WCError.Code.sessionNotActivated.rawValue }
        if case .failure(let error) = encoded { return Self.code(error) }
        return nil
    }

    private func makeTransfer(_ id: String, _ userInfo: [String: Any]) -> WatchUserInfoTransfer {
        WatchUserInfoTransfer(userInfo: userInfo, isTransferring: { [weak self] in self?.isOutstanding(id) ?? false },
                              cancel: { [weak self] in self?.cancel(id) })
    }

    private func makeTransfer(_ id: String, _ file: URL, _ metadata: [String: Any]?, _ size: Int64) -> WatchFileTransfer {
        WatchFileTransfer(file: WatchFile(fileURL: file, metadata: metadata), progress: Progress(totalUnitCount: max(size, 1)),
                          isTransferring: { [weak self] in self?.isOutstanding(id) ?? false }, cancel: { [weak self] in self?.cancel(id) })
    }

    private func isOutstanding(_ id: String) -> Bool { queue.sync { outgoing.contains { $0.id == id } } }

    private func cancel(_ id: String) {
        queue.async { [self] in
            outgoing.removeAll { $0.id == id }
            send(FrameHeader(.cancel, id: id))
        }
    }

    private func upload(_ item: Outgoing) {
        guard connected else { return }
        connection?.send(Frame(item.header, item.payload))
        guard let file = item.file else { return }
        guard let handle = try? FileHandle(forReadingFrom: file.file.fileURL) else {
            outgoing.removeAll { $0.id == item.id }
            send(FrameHeader(.cancel, id: item.id))
            return notify { $0.session($1, didFinish: file, error: Self.error(WCError.Code.fileAccessDenied.rawValue)) }
        }
        file.progress.completedUnitCount = 0
        uploadChunk(item, handle, generation)
    }

    private func uploadChunk(_ item: Outgoing, _ handle: FileHandle, _ current: Int) {
        guard generation == current, outgoing.contains(where: { $0.id == item.id }) else { try? handle.close(); return }
        guard let chunk = try? handle.read(upToCount: RelayWire.fileChunkSize), !chunk.isEmpty else {
            try? handle.close()
            return send(FrameHeader(.fileEnd, id: item.id))
        }
        connection?.send(Frame(FrameHeader(.fileChunk, id: item.id), chunk)) { [weak self] in
            self?.queue.async {
                guard let progress = item.file?.progress else { return }
                progress.completedUnitCount = min(progress.completedUnitCount + Int64(chunk.count), progress.totalUnitCount - 1)
                self?.uploadChunk(item, handle, current)
            }
        }
    }

    // MARK: - Receiving

    private func receive(_ frame: Frame) {
        let header = frame.header
        let id = header.id ?? ""
        switch header.kind {
        case .welcome:
            welcomed(frame)
        case .reject:
            stop(header.text ?? "rejected by relay")
        case .kicked:
            stop("another instance of this app connected")
        case .peer:
            #if os(iOS)
            if let held = frame.header.heldSlots, foreground { wakeRequests?.rebuild(except: Set(held)) }
            #endif
            setPeer(reachable: header.reachable ?? false, paired: header.paired ?? false)
        case .message:
            receiveMessage(frame, id)
        case .result:
            guard let message = pending.removeValue(forKey: id) else { return }
            if let code = header.code { fail(message.error, code) }
        case .reply:
            guard let message = pending.removeValue(forKey: id) else { return }
            lastActivity = Date()
            if let code = header.code { return fail(message.error, code) }
            delegateQueue.async { message.reply?(frame) }
        case .context:
            send(FrameHeader(.ack, id: id))
            guard remember(id) else { return }
            lastActivity = Date()
            receivedContext = PayloadCodec.decode(frame.payload)
            let context = receivedContext
            notify { $0.session($1, didReceiveApplicationContext: context) }
        case .userInfo:
            deliver(id) { delegate, session in delegate.session(session, didReceiveUserInfo: PayloadCodec.decode(frame.payload)) }
        case .fileBegin:
            beginFile(frame, id)
        case .fileChunk:
            try? incoming[id]?.handle.write(contentsOf: frame.payload)
        case .fileEnd:
            guard let item = incoming.removeValue(forKey: id) else { return }
            try? item.handle.close()
            deliver(id, cleanup: item.url.deletingLastPathComponent()) { delegate, session in
                delegate.session(session, didReceive: WatchFile(fileURL: item.url, metadata: item.metadata))
            }
        case .accepted:
            outgoing.first { $0.id == id }?.accepted = true
        case .outstanding:
            restore(frame, id)
        case .finished:
            send(FrameHeader(.finishedAck, id: id))
            guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
            let item = outgoing.remove(at: index), error = header.code.map(Self.error)
            if let transfer = item.userInfo { notify { $0.session($1, didFinish: transfer, error: error) } }
            if let transfer = item.file {
                if error == nil { transfer.progress.completedUnitCount = transfer.progress.totalUnitCount }
                notify { $0.session($1, didFinish: transfer, error: error) }
            }
        case .reset:
            sentContext = [:]
            sentContextFrame = nil
            receivedContext = [:]
            outgoing = []
        case .hello, .state, .ack, .cancel, .finishedAck, .launchPeer:
            break
        }
    }

    private func receiveMessage(_ frame: Frame, _ id: String) {
        if let deadline = frame.header.deadline, Date().timeIntervalSince1970 > deadline {
            return send(stateHeader().with { $0.id = id })
        }
        send(FrameHeader(.ack, id: id))
        guard remember(id) else { return }
        lastActivity = Date()
        let isData = frame.header.type == .messageData
        guard frame.header.expectsReply == true else {
            return notify {
                isData ? $0.session($1, didReceiveMessageData: frame.payload)
                    : $0.session($1, didReceiveMessage: PayloadCodec.decode(frame.payload))
            }
        }
        openReplies.insert(id)
        let answer: (Result<Data, Error>) -> Void = { [weak self] result in
            self?.queue.async {
                guard let self, self.openReplies.remove(id) != nil else { return }
                self.lastActivity = Date()
                switch result {
                case .success(let data): self.send(FrameHeader(.reply, id: id), data)
                case .failure: self.send(FrameHeader(.reply, id: id).with { $0.code = RelayErrorCode.messageReplyFailed })
                }
            }
        }
        notify { delegate, session in
            if isData {
                delegate.session(session, didReceiveMessageData: frame.payload) { data in
                    answer(Result { try PayloadCodec.checkSize(data.count, as: .messageData); return data })
                }
            } else {
                delegate.session(session, didReceiveMessage: PayloadCodec.decode(frame.payload)) { reply in
                    answer(Result { try PayloadCodec.encode(reply, as: .message) })
                }
            }
        }
    }

    private func beginFile(_ frame: Frame, _ id: String) {
        if storage.isProcessed(id) { return send(FrameHeader(.ack, id: id)) }
        guard !delivering.contains(id) else { return }
        let directory = storage.inbox.appendingPathComponent(id)
        let name = URL(fileURLWithPath: frame.header.name ?? "file").lastPathComponent
        let url = directory.appendingPathComponent(name.isEmpty || name == "/" ? "file" : name)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        incoming[id] = Incoming(url: url, handle: handle, metadata: frame.payload.isEmpty ? nil : PayloadCodec.decode(frame.payload))
    }

    private func deliver(_ id: String, cleanup: URL? = nil, _ body: @escaping (WatchSessionDelegate, WatchSessionProtocol) -> Void) {
        if storage.isProcessed(id) { return send(FrameHeader(.ack, id: id)) }
        guard delivering.insert(id).inserted else { return }
        lastActivity = Date()
        notify(body) { [self] in
            if let cleanup { try? FileManager.default.removeItem(at: cleanup) }
            queue.async {
                self.storage.markProcessed(id)
                self.delivering.remove(id)
                self.lastActivity = Date()
                self.send(FrameHeader(.ack, id: id))
            }
        }
    }

    private func restore(_ frame: Frame, _ id: String) {
        if let known = outgoing.first(where: { $0.id == id }) { return known.accepted = true }
        let item = Outgoing(id: id, header: frame.header, payload: frame.payload)
        item.accepted = true
        if frame.header.type == .file {
            let url = URL(fileURLWithPath: "/").appendingPathComponent(frame.header.name ?? "file")
            item.file = makeTransfer(id, url, frame.payload.isEmpty ? nil : PayloadCodec.decode(frame.payload), frame.header.size ?? 0)
        } else {
            item.userInfo = makeTransfer(id, PayloadCodec.decode(frame.payload))
        }
        outgoing.append(item)
    }

    private func remember(_ id: String) -> Bool {
        guard !seen.contains(id) else { return false }
        seen.append(id)
        if seen.count > 500 { seen.removeFirst(seen.count - 500) }
        return true
    }

    // MARK: - Helpers

    private func send(_ header: FrameHeader, _ payload: Data = Data()) { connection?.send(Frame(header, payload)) }

    private func notify(_ body: @escaping (WatchSessionDelegate, WatchSessionProtocol) -> Void, then: (() -> Void)? = nil) {
        delegateQueue.async { [self] in
            if let delegate { body(delegate, self) }
            then?()
        }
    }

    fileprivate func forward(_ body: (WatchSessionDelegate, WatchSessionProtocol) -> Void) {
        if let delegate { body(delegate, self) }
    }

    private func fail(_ handler: ((Error) -> Void)?, _ code: Int) {
        guard let handler else { return }
        delegateQueue.async { handler(Self.error(code)) }
    }

    private static func error(_ code: Int) -> Error { WCError(WCError.Code(rawValue: code) ?? .genericError) }

    private static func code(_ error: Error) -> Int {
        switch error as? PayloadError {
        case .unsupportedTypes: return WCError.Code.payloadUnsupportedTypes.rawValue
        case .tooLarge: return WCError.Code.payloadTooLarge.rawValue
        case nil: return WCError.Code.genericError.rawValue
        }
    }
}

private final class SystemForwarder: WatchSessionDelegate {
    unowned let owner: SimulatorWatchSession
    init(owner: SimulatorWatchSession) { self.owner = owner }

    func session(_ session: WatchSessionProtocol, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        owner.forward { $0.session($1, activationDidCompleteWith: state, error: error) }
    }
    func sessionReachabilityDidChange(_ session: WatchSessionProtocol) { owner.forward { $0.sessionReachabilityDidChange($1) } }
    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any]) {
        owner.forward { $0.session($1, didReceiveMessage: message) }
    }
    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        owner.forward { $0.session($1, didReceiveMessage: message, replyHandler: replyHandler) }
    }
    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data) {
        owner.forward { $0.session($1, didReceiveMessageData: messageData) }
    }
    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        owner.forward { $0.session($1, didReceiveMessageData: messageData, replyHandler: replyHandler) }
    }
    func session(_ session: WatchSessionProtocol, didReceiveApplicationContext applicationContext: [String: Any]) {
        owner.forward { $0.session($1, didReceiveApplicationContext: applicationContext) }
    }
    func session(_ session: WatchSessionProtocol, didReceiveUserInfo userInfo: [String: Any]) {
        owner.forward { $0.session($1, didReceiveUserInfo: userInfo) }
    }
    func session(_ session: WatchSessionProtocol, didFinish userInfoTransfer: WatchUserInfoTransfer, error: Error?) {
        owner.forward { $0.session($1, didFinish: userInfoTransfer, error: error) }
    }
    func session(_ session: WatchSessionProtocol, didFinish fileTransfer: WatchFileTransfer, error: Error?) {
        owner.forward { $0.session($1, didFinish: fileTransfer, error: error) }
    }
    func session(_ session: WatchSessionProtocol, didReceive file: WatchFile) { owner.forward { $0.session($1, didReceive: file) } }
    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WatchSessionProtocol) { owner.forward { $0.sessionDidBecomeInactive($1) } }
    func sessionDidDeactivate(_ session: WatchSessionProtocol) { owner.forward { $0.sessionDidDeactivate($1) } }
    func sessionWatchStateDidChange(_ session: WatchSessionProtocol) { owner.forward { $0.sessionWatchStateDidChange($1) } }
    #else
    func sessionCompanionAppInstalledDidChange(_ session: WatchSessionProtocol) { owner.forward { $0.sessionCompanionAppInstalledDidChange($1) } }
    #endif
}
#endif
