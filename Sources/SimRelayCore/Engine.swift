import Foundation
import SimRelayWire

public protocol EndpointLink: AnyObject {
    func send(_ frame: Frame, completion: (() -> Void)?)
    func close()
}

public protocol WakeHandle: AnyObject {
    func fire()
    func discard()
}

public protocol RelayScheduler: AnyObject {
    var now: Double { get }
    @discardableResult func after(_ seconds: Double, _ work: @escaping () -> Void) -> DispatchWorkItem
}

public struct EngineTiming: Sendable {
    public var ack = 2.0
    public var debuggerAck = 60.0
    public var ackGrace = 0.25
    public var reply = 60.0
    public var wake = 10.0
    public var inactiveFailure = 2.0
    public var transferTTL = 6.0 * 3600
    public init() {}
}

public enum Simulation: Equatable, Sendable {
    case online
    case offline
    case delay(milliseconds: Int)

    public var label: String {
        switch self {
        case .online: return "online"
        case .offline: return "offline"
        case .delay(let ms): return "delay \(ms)ms"
        }
    }
}

public struct RejectedClient: Codable, Sendable, Equatable {
    public var udid: String
    public var bundleId: String
    public var companionBundleId: String
    public var protocolVersion: Int
    public var reason: String
    public var pid: Int32?
}

final class Side {
    let role: DeviceRole
    var bundleId: String?
    var installId: String?
    var hello: Hello?
    var link: EndpointLink?
    var active = false
    var lease: Double?
    var suspect = false
    var context: StoredContext?
    var contextInFlight = false
    var items: [StoredItem] = []
    var wakes: [(slot: String, handle: WakeHandle)] = []
    var wakeStamps: [String: Int64] = [:]
    var lastPeerFrame: FrameHeader?

    init(_ role: DeviceRole) { self.role = role }
}

final class Domain {
    let pairId: String
    let companionBundleId: String
    var pair: DevicePair?
    let phone = Side(.phone)
    let watch = Side(.watch)
    var mark = 0
    var autoWake = true
    var simulation = Simulation.online
    var wakeInProgress = false

    var id: String { "\(pairId)/\(companionBundleId)" }

    init(pairId: String, companionBundleId: String, pair: DevicePair?) {
        self.pairId = pairId
        self.companionBundleId = companionBundleId
        self.pair = pair
    }

    func side(_ role: DeviceRole) -> Side { role == .phone ? phone : watch }
}

private final class Inflight {
    enum Stage { case waitingWake, sent, acked }
    let id: String
    let domain: Domain
    let from: Side
    let to: Side
    let header: FrameHeader
    var payload: Data
    let seq: Int
    var stage = Stage.waitingWake
    var timer: DispatchWorkItem?

    init(id: String, domain: Domain, from: Side, to: Side, header: FrameHeader, payload: Data, seq: Int) {
        self.id = id
        self.domain = domain
        self.from = from
        self.to = to
        self.header = header
        self.payload = payload
        self.seq = seq
    }
}

private final class Waiter {
    let domain: Domain
    let after: Int
    let filter: WaitFilter
    let done: (WaitOutcome) -> Void

    init(domain: Domain, after: Int, filter: WaitFilter, done: @escaping (WaitOutcome) -> Void) {
        self.domain = domain
        self.after = after
        self.filter = filter
        self.done = done
    }
}

public final class RelayEngine {
    public private(set) var pairTable: PairTable
    public var rejected: [RejectedClient] { rejections.filter { $0.pid.map(isAlive) ?? true } }
    private var rejections: [RejectedClient] = []
    private let scheduler: RelayScheduler
    private let timing: EngineTiming
    private let store: Store
    private let reloadPairs: () -> PairTable
    private let isTestClone: (String) -> Bool
    private let isTraced: (Int32) -> Bool
    private let isAlive: (Int32) -> Bool
    public var launchPeer: ((_ udid: String, _ bundleId: String) -> Void)?

    private(set) var domains: [String: Domain] = [:]
    private var members: [ObjectIdentifier: (Domain, Side)] = [:]
    private var inflight: [String: Inflight] = [:]
    private var uploads: [String: FileHandle] = [:]
    private var events: [RelayEvent] = []
    private var nextSeq = 1
    private var waiters: [UUID: Waiter] = [:]
    private var saveScheduled = false
    private static let eventLimit = 5000

    public init(scheduler: RelayScheduler, directory: URL, timing: EngineTiming = EngineTiming(),
                reloadPairs: @escaping () -> PairTable, isTestClone: @escaping (String) -> Bool = { _ in false },
                isTraced: @escaping (Int32) -> Bool = { _ in false },
                isAlive: @escaping (Int32) -> Bool = { _ in true }) throws {
        self.scheduler = scheduler
        self.timing = timing
        self.store = try Store(directory: directory)
        self.reloadPairs = reloadPairs
        self.isTestClone = isTestClone
        self.isTraced = isTraced
        self.isAlive = isAlive
        self.pairTable = reloadPairs()
        restore()
        scheduleSweep()
    }

    public var lastSeq: Int { nextSeq - 1 }

    // MARK: - Connections

    public func attach(_ link: EndpointLink, hello: Hello) {
        var hello = hello
        guard hello.protocolVersion == RelayWire.protocolVersion else {
            return reject(link, hello, "protocol version \(hello.protocolVersion) does not match relay version \(RelayWire.protocolVersion); run sim-relay install and rebuild the app")
        }
        if pairTable.pair(containing: hello.udid) == nil {
            pairsChanged()
            if pairTable.pair(containing: hello.udid) == nil, isTestClone(hello.udid) {
                return reject(link, hello, "Xcode parallel-testing clone has no watch pairing; pair the original simulator or disable parallel testing")
            }
        }
        rejections.removeAll { $0.udid == hello.udid && $0.bundleId == hello.bundleId }
        let pair = pairTable.pair(containing: hello.udid)
        if let pair { hello.role = pair.phone == hello.udid ? .phone : .watch }
        let domain = domain(pairId: pair?.id ?? "unpaired-\(hello.udid)", companion: hello.companionBundleId, pair: pair)
        let side = domain.side(hello.role)

        if let old = side.link {
            old.send(Frame(FrameHeader(.kicked)), completion: nil)
            disconnect(old, domain, side)
            old.close()
        }
        if let known = side.installId, known != hello.installId { clearInstallation(domain, side) }
        side.installId = hello.installId
        side.bundleId = hello.bundleId
        side.hello = hello
        side.link = link
        side.active = false
        side.lease = nil
        side.suspect = false
        side.lastPeerFrame = nil
        members[ObjectIdentifier(link)] = (domain, side)

        for item in side.items where item.state != .uploading {
            var header = FrameHeader(.outstanding, id: item.id, type: item.type)
            header.name = item.name
            header.size = item.size
            link.send(Frame(header, (try? Data(contentsOf: store.payloadURL(item.id))) ?? Data()), completion: nil)
        }
        let peer = peerHeader(domain, side)
        side.lastPeerFrame = peer
        let welcome = peer.with { $0.kind = .welcome; $0.text = RelayWire.service }
        let contexts = WelcomeState(sentContext: side.context?.payload, receivedContext: domain.side(side.role.peer).context?.payload)
        link.send(Frame(welcome, contexts.encoded()), completion: nil)
        for item in side.items where item.state == .finished { notifyFinished(side, item) }
        save()
        refresh(domain)
    }

    public func detach(_ link: EndpointLink) {
        guard let (domain, side) = members[ObjectIdentifier(link)] else { return }
        disconnect(link, domain, side)
        refresh(domain)
    }

    private func disconnect(_ link: EndpointLink, _ domain: Domain, _ side: Side) {
        members[ObjectIdentifier(link)] = nil
        side.link = nil
        side.hello = nil
        side.active = false
        side.lease = nil
        side.lastPeerFrame = nil
        let peer = domain.side(side.role.peer)
        peer.contextInFlight = false
        for index in peer.items.indices where peer.items[index].state == .sending { peer.items[index].state = .ready }
        for item in side.items where item.state == .uploading {
            try? uploads.removeValue(forKey: item.id)?.close()
        }
        for message in inflight.values where message.domain === domain {
            if message.from === side {
                finish(message, code: RelayErrorCode.deliveryFailed)
            } else if message.stage != .waitingWake {
                finish(message, code: message.stage == .acked ? RelayErrorCode.messageReplyFailed : RelayErrorCode.deliveryFailed)
            }
        }
    }

    private func reject(_ link: EndpointLink, _ hello: Hello, _ reason: String) {
        rejections.removeAll { $0.udid == hello.udid && $0.bundleId == hello.bundleId }
        rejections.append(RejectedClient(udid: hello.udid, bundleId: hello.bundleId, companionBundleId: hello.companionBundleId,
                                       protocolVersion: hello.protocolVersion, reason: reason, pid: hello.pid))
        var header = FrameHeader(.reject)
        header.text = reason
        link.send(Frame(header)) { [weak link] in link?.close() }
        for waiter in waiters.values where waiter.domain.companionBundleId == hello.companionBundleId
            && waiter.domain.pair?.contains(hello.udid) == true {
            complete(waiter, .environment(reason))
        }
    }

    public func addWake(udid: String, bundleId: String, slot: String, stamp: Int64 = 0, handle: WakeHandle) {
        if pairTable.pair(containing: udid) == nil { pairsChanged() }
        guard let pair = pairTable.pair(containing: udid), pair.phone == udid else { return }
        let domain = domain(pairId: pair.id, companion: bundleId, pair: pair)
        domain.phone.bundleId = domain.phone.bundleId ?? bundleId
        let newest = domain.phone.wakeStamps[slot] ?? 0
        guard stamp >= newest else { return handle.discard() }
        if stamp > newest {
            domain.phone.wakes.filter { $0.slot == slot }.forEach { $0.handle.discard() }
            domain.phone.wakeStamps[slot] = stamp
        }
        domain.phone.wakes.removeAll { $0.slot == slot }
        domain.phone.wakes.append((slot, handle))
        refresh(domain)
    }

    public func removeWake(_ handle: WakeHandle) {
        for domain in domains.values where domain.phone.wakes.contains(where: { $0.handle === handle }) {
            domain.phone.wakes.removeAll { $0.handle === handle }
            refresh(domain)
        }
    }

    public func pairsChanged() {
        let table = reloadPairs()
        guard table != pairTable else { return }
        pairTable = table
        for domain in domains.values {
            let current = domain.pair.flatMap { old in table.pairs.first { $0 == old } }
            let linked = [domain.phone, domain.watch].filter { $0.link != nil }
            let outdated = linked.contains { side in
                table.pair(containing: side.hello!.udid)?.id != domain.pair?.id
            }
            domain.pair = current
            if outdated {
                for side in linked {
                    guard let link = side.link else { continue }
                    disconnect(link, domain, side)
                    link.close()
                }
                for waiter in waiters.values where waiter.domain === domain {
                    complete(waiter, .environment("simulator pairing changed"))
                }
            }
        }
        if table.source == .deviceSet { removeUnpairedDomains() }
    }

    private func removeUnpairedDomains() {
        for (key, domain) in domains where domain.pair == nil && domain.phone.link == nil && domain.watch.link == nil {
            for waiter in waiters.values where waiter.domain === domain { complete(waiter, .environment("simulator pairing changed")) }
            for item in domain.phone.items + domain.watch.items { store.remove(item.id) }
            domains[key] = nil
        }
        save()
    }

    // MARK: - Frames

    public func receive(_ frame: Frame, from link: EndpointLink) {
        guard let (domain, side) = members[ObjectIdentifier(link)] else { return }
        let wasSuspect = side.suspect
        if wasSuspect {
            side.suspect = false
            refresh(domain)
        }
        let header = frame.header
        switch header.kind {
        case .state:
            side.active = header.active ?? false
            side.lease = header.lease.map { scheduler.now + $0 }
            if let lease = header.lease {
                scheduler.after(lease + 0.01) { [weak self, weak domain] in
                    guard let self, let domain else { return }
                    self.refresh(domain)
                }
            }
            refresh(domain)
            if !wasSuspect, let id = header.id { expire(id, domain, side) }
            if side.role == .phone, side.active, side.lease == nil {
                side.link?.send(Frame(peerHeader(domain, side).with { $0.heldSlots = side.wakes.map(\.slot) }), completion: nil)
            }
        case .message:
            submit(frame, domain, side)
        case .ack:
            if let id = header.id { acknowledge(id, domain, side) }
        case .reply:
            guard let id = header.id, let message = inflight[id], message.to === side else { return }
            message.from.link?.send(frame, completion: nil)
            retire(message)
            update(message.seq) { $0.status = .replied }
        case .context:
            submitContext(frame, domain, side)
        case .userInfo:
            submitUserInfo(frame, domain, side)
        case .fileBegin:
            beginUpload(frame, domain, side)
        case .fileChunk:
            if let id = header.id { try? uploads[id]?.write(contentsOf: frame.payload) }
        case .fileEnd:
            if let id = header.id { endUpload(id, domain, side) }
        case .cancel:
            if let id = header.id { cancelTransfer(id, domain, side) }
        case .finishedAck:
            side.items.removeAll { $0.id == header.id && $0.state == .finished }
            if let id = header.id { store.remove(id) }
            save()
        case .launchPeer:
            let peer = domain.side(side.role.peer)
            if let pair = domain.pair {
                launchPeer?(peer.role == .phone ? pair.phone : pair.watch, bundleId(domain, peer.role))
            }
        case .hello, .welcome, .reject, .kicked, .peer, .result, .reset, .accepted, .finished, .outstanding:
            break
        }
    }

    // MARK: - Messages

    private func submit(_ frame: Frame, _ domain: Domain, _ from: Side) {
        guard let id = frame.header.id, inflight[id] == nil else { return }
        let to = domain.side(from.role.peer)
        let seq = record(domain, from.role, frame.header.type ?? .message, frame.header.path, frame.payload.count,
                         expectsReply: frame.header.expectsReply ?? false, status: .pending)
        let message = Inflight(id: id, domain: domain, from: from, to: to, header: frame.header, payload: frame.payload, seq: seq)
        inflight[id] = message
        if available(domain, to) {
            transmit(message)
        } else if canWake(domain, to) {
            armWakeTimeout(message)
            wakePhone(domain)
        } else {
            finish(message, code: RelayErrorCode.notReachable)
        }
    }

    private func armWakeTimeout(_ message: Inflight) {
        message.timer?.cancel()
        message.timer = scheduler.after(timing.wake) { [weak self, weak message] in
            guard let self, let message, self.inflight[message.id] === message else { return }
            self.finish(message, code: RelayErrorCode.deliveryFailed)
        }
    }

    private func transmit(_ message: Inflight) {
        message.timer?.cancel()
        message.stage = .sent
        if case .delay(let ms) = message.domain.simulation {
            message.timer = scheduler.after(Double(ms) / 1000) { [weak self, weak message] in
                guard let self, let message, self.inflight[message.id] === message else { return }
                self.available(message.domain, message.to) ? self.transmitNow(message) : self.finish(message, code: RelayErrorCode.notReachable)
            }
        } else {
            transmitNow(message)
        }
    }

    private func transmitNow(_ message: Inflight) {
        let timeout = isDebugged(message.to) ? timing.debuggerAck : timing.ack
        let header = message.header.with { $0.deadline = scheduler.now + timeout }
        message.to.link?.send(Frame(header, message.payload), completion: nil)
        message.timer = scheduler.after(timeout + timing.ackGrace) { [weak self, weak message] in
            guard let self, let message, self.inflight[message.id] === message else { return }
            message.to.suspect = true
            if self.canWake(message.domain, message.to) {
                message.stage = .waitingWake
                self.armWakeTimeout(message)
                self.wakePhone(message.domain)
            } else {
                self.finish(message, code: RelayErrorCode.deliveryFailed)
            }
            self.refresh(message.domain)
        }
    }

    private func expire(_ id: String, _ domain: Domain, _ side: Side) {
        guard let message = inflight[id], message.to === side, message.stage == .sent else { return }
        if !canWake(domain, side) {
            finish(message, code: RelayErrorCode.deliveryFailed)
        } else if available(domain, side) {
            transmit(message)
        }
    }

    func isDebugged(_ side: Side) -> Bool {
        guard let hello = side.hello else { return false }
        return hello.debuggerAttached || hello.pid.map(isTraced) == true
    }

    private func acknowledge(_ id: String, _ domain: Domain, _ side: Side) {
        if let message = inflight[id], message.to === side {
            update(message.seq) { $0.status = .delivered }
            if message.header.expectsReply == true {
                message.stage = .acked
                message.timer?.cancel()
                message.timer = scheduler.after(timing.reply) { [weak self, weak message] in
                    guard let self, let message, self.inflight[message.id] === message else { return }
                    self.finish(message, code: RelayErrorCode.messageReplyTimedOut)
                }
            } else {
                message.from.link?.send(Frame(FrameHeader(.result, id: id)), completion: nil)
                retire(message)
            }
            return
        }
        let sender = domain.side(side.role.peer)
        if let context = sender.context, context.id == id {
            sender.contextInFlight = false
            sender.context?.undelivered = false
            update(context.seq) { $0.status = .delivered }
            save()
        } else if let index = sender.items.firstIndex(where: { $0.id == id && $0.state == .sending }) {
            complete(domain, sender, index, code: nil)
            pump(domain, sender)
        } else if sender.contextInFlight {
            sender.contextInFlight = false
            pushContext(domain, sender)
        }
    }

    private func retire(_ message: Inflight) {
        message.timer?.cancel()
        inflight[message.id] = nil
    }

    private func finish(_ message: Inflight, code: Int) {
        retire(message)
        var header = FrameHeader(.result, id: message.id)
        header.code = code
        message.from.link?.send(Frame(header), completion: nil)
        update(message.seq) { $0.status = .failed; $0.errorCode = code }
    }

    // MARK: - Context

    private func submitContext(_ frame: Frame, _ domain: Domain, _ side: Side) {
        if let old = side.context, old.undelivered { update(old.seq) { $0.status = .superseded } }
        let seq = record(domain, side.role, .context, frame.header.path, frame.payload.count, expectsReply: false, status: .queued)
        side.context = StoredContext(id: frame.header.id ?? UUID().uuidString, payload: frame.payload, undelivered: true, seq: seq)
        save()
        pushContext(domain, side)
    }

    private func pushContext(_ domain: Domain, _ from: Side) {
        let to = domain.side(from.role.peer)
        guard let context = from.context, context.undelivered, !from.contextInFlight, available(domain, to) else { return }
        from.contextInFlight = true
        delayed(domain) { [weak self] in
            guard let self, from.contextInFlight else { return }
            guard let context = from.context, self.available(domain, to) else { return from.contextInFlight = false }
            to.link?.send(Frame(FrameHeader(.context, id: context.id), context.payload), completion: nil)
        }
    }

    // MARK: - Transfers

    private func submitUserInfo(_ frame: Frame, _ domain: Domain, _ side: Side) {
        guard let id = frame.header.id else { return }
        if !side.items.contains(where: { $0.id == id }) {
            guard (try? frame.payload.write(to: store.payloadURL(id))) != nil else { return }
            let seq = record(domain, side.role, .userInfo, frame.header.path, frame.payload.count, expectsReply: false, status: .queued)
            side.items.append(StoredItem(id: id, type: .userInfo, path: frame.header.path, name: nil, size: Int64(frame.payload.count),
                                         created: scheduler.now, seq: seq, state: .ready))
            save()
        }
        side.link?.send(Frame(FrameHeader(.accepted, id: id)), completion: nil)
        pump(domain, side)
    }

    private func beginUpload(_ frame: Frame, _ domain: Domain, _ side: Side) {
        guard let id = frame.header.id else { return }
        if let existing = side.items.first(where: { $0.id == id }), existing.state != .uploading { return }
        try? uploads.removeValue(forKey: id)?.close()
        FileManager.default.createFile(atPath: store.fileURL(id).path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard let handle = try? FileHandle(forWritingTo: store.fileURL(id)),
              (try? frame.payload.write(to: store.payloadURL(id))) != nil else { return }
        uploads[id] = handle
        guard !side.items.contains(where: { $0.id == id }) else { return }
        let size = frame.header.size ?? 0
        let seq = record(domain, side.role, .file, frame.header.path, Int(size), expectsReply: false, status: .queued)
        side.items.append(StoredItem(id: id, type: .file, path: frame.header.path, name: frame.header.name, size: size,
                                     created: scheduler.now, seq: seq, state: .uploading))
    }

    private func endUpload(_ id: String, _ domain: Domain, _ side: Side) {
        try? uploads.removeValue(forKey: id)?.close()
        guard let index = side.items.firstIndex(where: { $0.id == id }) else { return }
        if side.items[index].state == .uploading { side.items[index].state = .ready }
        side.link?.send(Frame(FrameHeader(.accepted, id: id)), completion: nil)
        save()
        pump(domain, side)
    }

    private func cancelTransfer(_ id: String, _ domain: Domain, _ side: Side) {
        guard let index = side.items.firstIndex(where: { $0.id == id && $0.state != .finished }) else { return }
        let item = side.items.remove(at: index)
        try? uploads.removeValue(forKey: id)?.close()
        store.remove(id)
        update(item.seq) { $0.status = .cancelled }
        save()
        pump(domain, side)
    }

    private func pump(_ domain: Domain, _ from: Side) {
        let to = domain.side(from.role.peer)
        for type in [PayloadType.userInfo, .file] {
            guard available(domain, to), !from.items.contains(where: { $0.type == type && $0.state == .sending }),
                  let index = from.items.firstIndex(where: { $0.type == type && $0.state == .ready }) else { continue }
            from.items[index].state = .sending
            let item = from.items[index]
            delayed(domain) { [weak self] in
                guard let self, let link = to.link,
                      from.items.contains(where: { $0.id == item.id && $0.state == .sending }) else { return }
                let payload = (try? Data(contentsOf: self.store.payloadURL(item.id))) ?? Data()
                if type == .userInfo {
                    link.send(Frame(FrameHeader(.userInfo, id: item.id), payload), completion: nil)
                } else {
                    var header = FrameHeader(.fileBegin, id: item.id)
                    header.name = item.name
                    header.size = item.size
                    link.send(Frame(header, payload), completion: nil)
                    if let handle = try? FileHandle(forReadingFrom: self.store.fileURL(item.id)) {
                        self.stream(item.id, handle, to: link)
                    }
                }
            }
        }
    }

    private func stream(_ id: String, _ handle: FileHandle, to link: EndpointLink) {
        guard members[ObjectIdentifier(link)] != nil else { return }
        guard let chunk = try? handle.read(upToCount: RelayWire.fileChunkSize), !chunk.isEmpty else {
            try? handle.close()
            link.send(Frame(FrameHeader(.fileEnd, id: id)), completion: nil)
            return
        }
        link.send(Frame(FrameHeader(.fileChunk, id: id), chunk)) { [weak self, weak link] in
            guard let self, let link else { return }
            self.scheduler.after(0) { self.stream(id, handle, to: link) }
        }
    }

    private func complete(_ domain: Domain, _ side: Side, _ index: Int, code: Int?) {
        side.items[index].state = .finished
        side.items[index].code = code
        let item = side.items[index]
        try? FileManager.default.removeItem(at: store.fileURL(item.id))
        update(item.seq) { $0.status = code == nil ? .delivered : .failed; $0.errorCode = code }
        notifyFinished(side, item)
        save()
    }

    private func notifyFinished(_ side: Side, _ item: StoredItem) {
        var header = FrameHeader(.finished, id: item.id, type: item.type)
        header.code = item.code
        side.link?.send(Frame(header), completion: nil)
    }

    private func scheduleSweep() {
        scheduler.after(60) { [weak self] in
            self?.sweep()
            self?.scheduleSweep()
        }
    }

    func sweep() {
        for domain in domains.values {
            for side in [domain.phone, domain.watch] {
                let expired = side.items.filter { scheduler.now - $0.created > timing.transferTTL }
                for item in expired {
                    if item.state == .finished {
                        side.items.removeAll { $0.id == item.id }
                        store.remove(item.id)
                    } else if item.state != .sending, let index = side.items.firstIndex(where: { $0.id == item.id }) {
                        complete(domain, side, index, code: RelayErrorCode.transferTimedOut)
                    }
                }
            }
        }
        save()
    }

    // MARK: - Reachability

    private func available(_ domain: Domain, _ side: Side) -> Bool {
        guard side.link != nil, side.active, !side.suspect, domain.simulation != .offline, domain.pair != nil else { return false }
        return side.lease.map { $0 > scheduler.now } ?? true
    }

    private func canWake(_ domain: Domain, _ side: Side) -> Bool {
        side.role == .phone && domain.autoWake && domain.simulation != .offline && domain.pair != nil
            && (domain.wakeInProgress || !side.wakes.isEmpty)
    }

    private func reachable(_ domain: Domain, _ side: Side) -> Bool { available(domain, side) || canWake(domain, side) }

    private func wakePhone(_ domain: Domain) {
        guard !domain.wakeInProgress, !domain.phone.wakes.isEmpty else { return }
        domain.wakeInProgress = true
        domain.phone.wakes.removeFirst().handle.fire()
        scheduler.after(timing.wake) { [weak self, weak domain] in
            guard let self, let domain, domain.wakeInProgress else { return }
            domain.wakeInProgress = false
            self.refresh(domain)
        }
    }

    private func peerHeader(_ domain: Domain, _ side: Side) -> FrameHeader {
        var header = FrameHeader(.peer)
        header.paired = domain.pair != nil
        header.reachable = reachable(domain, domain.side(side.role.peer))
        return header
    }

    private func refresh(_ domain: Domain) {
        for side in [domain.phone, domain.watch] {
            if available(domain, side) {
                if side.role == .phone { domain.wakeInProgress = false }
                for message in inflight.values.filter({ $0.to === side && $0.stage == .waitingWake }).sorted(by: { $0.seq < $1.seq }) {
                    transmit(message)
                }
                let peer = domain.side(side.role.peer)
                pushContext(domain, peer)
                pump(domain, peer)
            } else if inflight.values.contains(where: { $0.to === side && $0.stage != .waitingWake }) {
                scheduler.after(timing.inactiveFailure) { [weak self] in
                    guard let self, !self.available(domain, side) else { return }
                    for message in self.inflight.values where message.to === side && message.stage == .acked {
                        self.finish(message, code: RelayErrorCode.messageReplyFailed)
                    }
                }
            }
        }
        for side in [domain.phone, domain.watch] {
            guard let link = side.link else { continue }
            let header = peerHeader(domain, side)
            if header != side.lastPeerFrame {
                side.lastPeerFrame = header
                link.send(Frame(header), completion: nil)
            }
        }
    }

    private func delayed(_ domain: Domain, _ work: @escaping () -> Void) {
        if case .delay(let ms) = domain.simulation { scheduler.after(Double(ms) / 1000, work) } else { work() }
    }

    // MARK: - Control

    func setMark(_ domain: Domain) -> Int {
        domain.mark = lastSeq
        save()
        return domain.mark
    }

    func setAutoWake(_ domain: Domain, _ on: Bool) {
        domain.autoWake = on
        save()
        refresh(domain)
    }

    func setSimulation(_ domain: Domain, _ simulation: Simulation) {
        domain.simulation = simulation
        if simulation == .offline {
            for message in inflight.values where message.domain === domain {
                finish(message, code: message.stage == .acked ? RelayErrorCode.messageReplyFailed : RelayErrorCode.notReachable)
            }
        }
        refresh(domain)
    }

    func reset(_ domain: Domain) -> Int {
        for message in inflight.values where message.domain === domain { finish(message, code: RelayErrorCode.deliveryFailed) }
        for side in [domain.phone, domain.watch] {
            for item in side.items {
                try? uploads.removeValue(forKey: item.id)?.close()
                store.remove(item.id)
                if item.state != .finished { update(item.seq) { $0.status = .cancelled } }
            }
            side.items = []
            if let context = side.context, context.undelivered { update(context.seq) { $0.status = .cancelled } }
            side.context = nil
            side.contextInFlight = false
            side.link?.send(Frame(FrameHeader(.reset)), completion: nil)
        }
        rejections.removeAll { $0.companionBundleId == domain.companionBundleId && domain.pair?.contains($0.udid) == true }
        domain.simulation = .online
        domain.autoWake = true
        let mark = setMark(domain)
        refresh(domain)
        return mark
    }

    func delete(_ domain: Domain) -> Bool {
        guard domain.phone.link == nil, domain.watch.link == nil, domain.phone.wakes.isEmpty else { return false }
        for waiter in waiters.values where waiter.domain === domain { complete(waiter, .environment("session deleted")) }
        _ = reset(domain)
        domains[domain.id] = nil
        return true
    }

    private func clearInstallation(_ domain: Domain, _ side: Side) {
        for owner in [domain.phone, domain.watch] {
            for item in owner.items {
                store.remove(item.id)
                if item.state != .finished { update(item.seq) { $0.status = .cancelled } }
            }
            owner.items = []
        }
        if let context = side.context, context.undelivered { update(context.seq) { $0.status = .cancelled } }
        side.context = nil
        domain.side(side.role.peer).context?.undelivered = domain.side(side.role.peer).context != nil
    }

    func bundleId(_ domain: Domain, _ role: DeviceRole) -> String {
        domain.side(role).bundleId ?? (role == .phone ? domain.companionBundleId : domain.companionBundleId + ".watchkitapp")
    }

    func isAvailable(_ domain: Domain, _ role: DeviceRole) -> Bool { available(domain, domain.side(role)) }
    func isReachable(_ domain: Domain, _ role: DeviceRole) -> Bool { reachable(domain, domain.side(role)) }

    // MARK: - Events

    func events(in domain: Domain?, after seq: Int = 0, since: Double = 0) -> [RelayEvent] {
        events.filter { $0.seq > seq && $0.time >= since && (domain == nil || $0.domain == domain!.id) }
    }

    func wait(_ domain: Domain, after: Int?, filter: WaitFilter, done: @escaping (WaitOutcome) -> Void) -> UUID? {
        let after = after ?? domain.mark
        if let outcome = filter.evaluate(events(in: domain, after: after)) {
            done(outcome)
            return nil
        }
        if let client = rejected.first(where: { $0.companionBundleId == domain.companionBundleId && domain.pair?.contains($0.udid) == true }) {
            done(.environment(client.reason))
            return nil
        }
        let id = UUID()
        waiters[id] = Waiter(domain: domain, after: after, filter: filter, done: done)
        return id
    }

    func cancelWait(_ id: UUID) { waiters[id] = nil }

    private func complete(_ waiter: Waiter, _ outcome: WaitOutcome) {
        guard let id = waiters.first(where: { $0.value === waiter })?.key else { return }
        waiters[id] = nil
        waiter.done(outcome)
    }

    private func record(_ domain: Domain, _ from: DeviceRole, _ type: PayloadType, _ path: String?, _ bytes: Int,
                        expectsReply: Bool, status: RelayEvent.Status) -> Int {
        let seq = nextSeq
        nextSeq += 1
        events.append(RelayEvent(seq: seq, time: scheduler.now, domain: domain.id, direction: .init(from: from), type: type,
                                 path: path, bytes: bytes, expectsReply: expectsReply, status: status))
        if events.count > Self.eventLimit + 500 { events.removeFirst(events.count - Self.eventLimit) }
        save()
        return seq
    }

    private func update(_ seq: Int, _ change: (inout RelayEvent) -> Void) {
        guard let first = events.first?.seq, seq >= first, seq - first < events.count else { return }
        let index = seq - first
        change(&events[index])
        if events[index].status != .pending, events[index].status != .queued {
            events[index].durationMs = ((scheduler.now - events[index].time) * 10_000).rounded() / 10
        }
        for waiter in waiters.values where waiter.domain.id == events[index].domain {
            if let outcome = waiter.filter.evaluate(events(in: waiter.domain, after: waiter.after)) { complete(waiter, outcome) }
        }
    }

    // MARK: - Domains and persistence

    private func domain(pairId: String, companion: String, pair: DevicePair?) -> Domain {
        let key = "\(pairId)/\(companion)"
        if let domain = domains[key] {
            domain.pair = pair
            return domain
        }
        let domain = Domain(pairId: pairId, companionBundleId: companion, pair: pair)
        domains[key] = domain
        return domain
    }

    private func restore() {
        let state = store.load()
        nextSeq = state.nextSeq > 1 ? state.nextSeq + 1000 : 1
        for stored in state.domains {
            guard let pair = pairTable.pairs.first(where: { $0.id == stored.pairId }) else { continue }
            let domain = domain(pairId: stored.pairId, companion: stored.companionBundleId, pair: pair)
            domain.mark = stored.mark
            domain.autoWake = stored.autoWake
            for (side, saved) in [(domain.phone, stored.phone), (domain.watch, stored.watch)] {
                side.bundleId = saved.bundleId
                side.installId = saved.installId
                side.context = saved.context
                side.items = saved.items.filter { $0.state != .uploading }.map { item in
                    var item = item
                    if item.state == .sending { item.state = .ready }
                    return item
                }
            }
        }
        store.removeOrphans(keeping: Set(domains.values.flatMap { ($0.phone.items + $0.watch.items).map(\.id) }))
    }

    private func save() {
        guard !saveScheduled else { return }
        saveScheduled = true
        scheduler.after(0.05) { [weak self] in self?.flush() }
    }

    public func flush() {
        saveScheduled = false
        func stored(_ side: Side) -> StoredSide {
            StoredSide(bundleId: side.bundleId, installId: side.installId, context: side.context, items: side.items)
        }
        store.save(StoredState(nextSeq: nextSeq, domains: domains.values.filter { $0.pair != nil }.map {
            StoredDomain(pairId: $0.pairId, companionBundleId: $0.companionBundleId, mark: $0.mark, autoWake: $0.autoWake,
                         phone: stored($0.phone), watch: stored($0.watch))
        }))
    }
}
