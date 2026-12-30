import Foundation
import SimRelayWire

public final class QueueScheduler: RelayScheduler {
    private let queue: DispatchQueue
    public init(queue: DispatchQueue) { self.queue = queue }
    public var now: Double { Date().timeIntervalSince1970 }
    public func after(_ seconds: Double, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }
}

public struct ServerOptions {
    public var port: UInt16
    public var stateDirectory: URL
    public var build: String
    public var timing = EngineTiming()
    public var wakeKeepAlive = 20.0
    public var page: ((_ token: String) -> String)?
    public var pairs: (() -> PairTable)?
    public var log: (String) -> Void = { _ in }

    public init(port: UInt16, stateDirectory: URL, build: String) {
        self.port = port
        self.stateDirectory = stateDirectory
        self.build = build
    }
}

public final class RelayServer {
    private let queue = DispatchQueue(label: "sim-relay")
    private let options: ServerOptions
    private let engine: RelayEngine
    private let resolver = PairResolver()
    private let guardRules: RequestGuard
    private var listeners: [DispatchSourceRead] = []
    private var clients: [ObjectIdentifier: AnyObject] = [:]

    public init(options: ServerOptions) throws {
        self.options = options
        guardRules = RequestGuard(port: options.port, token: UUID().uuidString)
        let resolver = resolver
        engine = try RelayEngine(scheduler: QueueScheduler(queue: queue), directory: options.stateDirectory, timing: options.timing,
                                 reloadPairs: options.pairs ?? { resolver.load() }, isTestClone: Simctl.isTestClone,
                                 isTraced: isProcessTraced, isAlive: { kill($0, 0) == 0 || errno == EPERM })
        engine.launchPeer = { udid, bundleId in
            DispatchQueue.global().async { _ = Simctl.run(on: udid, ["launch", udid, bundleId]) }
        }
    }

    public func start(sockets: [Int32]) {
        queue.sync {
            for fd in sockets {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.accept(fd) }
                source.setCancelHandler { close(fd) }
                source.resume()
                listeners.append(source)
            }
            if options.pairs == nil { resolver.watch(on: queue) { [weak self] in self?.engine.pairsChanged() } }
        }
    }

    public func stop() {
        queue.sync {
            engine.flush()
            listeners.forEach { $0.cancel() }
            listeners = []
            for client in clients.values { (client as? Peer)?.connection.close() }
        }
    }

    private func accept(_ fd: Int32) {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { return }
            let peer = Peer(connection: SocketConnection(fd: client, queue: queue), server: self)
            clients[ObjectIdentifier(peer)] = peer
            peer.start()
        }
    }

    // MARK: - Peer

    private final class Peer: EndpointLink, WakeHandle {
        enum Mode { case unknown, app, http }
        let connection: SocketConnection
        unowned let server: RelayServer
        var mode = Mode.unknown
        var buffer = Data()
        var decoder = FrameDecoder()
        var attached = false
        var handled = false
        var answered = false
        var waitId: UUID?

        init(connection: SocketConnection, server: RelayServer) {
            self.connection = connection
            self.server = server
        }

        func start() {
            connection.onData = { [weak self] in self?.receive($0) }
            connection.onClose = { [weak self] in self?.closed() }
            connection.start()
        }

        func send(_ frame: Frame, completion: (() -> Void)?) { connection.send(frame.encoded(), completion: completion) }
        func close() { connection.closeAfterWrites() }
        func fire() { respond(HTTPResponse(type: "text/plain", body: Data(RelayWire.wakeToken.utf8))) }
        func discard() { respond(HTTPResponse(type: "text/plain", body: Data())) }

        // nsurlsessiond drops a silent request after about 65 s and a slow response body after about 4 min; interim responses avoid both.
        func keepWaiting() {
            server.queue.asyncAfter(deadline: .now() + server.options.wakeKeepAlive) { [weak self] in
                guard let self, !self.answered, !self.connection.closed else { return }
                self.connection.send(Data("HTTP/1.1 102 Processing\r\n\r\n".utf8))
                self.keepWaiting()
            }
        }

        func respond(_ response: HTTPResponse) {
            answered = true
            connection.send(response.encoded())
            connection.closeAfterWrites()
        }

        private func receive(_ data: Data) {
            switch mode {
            case .app:
                decoder.append(data)
                frames()
            case .http:
                request(data)
            case .unknown:
                buffer.append(data)
                let count = min(buffer.count, RelayWire.preface.count)
                if buffer.prefix(count) == RelayWire.preface.prefix(count) {
                    guard count == RelayWire.preface.count else { return }
                    mode = .app
                    connection.send(RelayWire.preface)
                    decoder.append(Data(buffer.dropFirst(count)))
                    buffer = Data()
                    frames()
                } else {
                    mode = .http
                    let first = buffer
                    buffer = Data()
                    request(first)
                }
            }
        }

        private func frames() {
            do {
                while !connection.closed, let frame = try decoder.next() {
                    if attached {
                        server.engine.receive(frame, from: self)
                    } else if frame.header.kind == .hello, let hello = frame.header.hello {
                        attached = true
                        server.options.log("hello \(hello.role.rawValue) \(hello.bundleId) \(hello.udid)")
                        server.engine.attach(self, hello: hello)
                    } else {
                        connection.close()
                    }
                }
            } catch {
                connection.close()
            }
        }

        private func request(_ data: Data) {
            guard !handled else { return }
            buffer.append(data)
            guard let request = HTTPRequest.parse(buffer) else {
                if buffer.count > HTTPRequest.maxLength { connection.close() }
                return
            }
            handled = true
            server.handle(request, self)
        }

        private func closed() {
            if attached { server.engine.detach(self) }
            if mode == .http { server.engine.removeWake(self) }
            if let waitId { server.engine.cancelWait(waitId) }
            server.clients[ObjectIdentifier(self)] = nil
        }
    }

    // MARK: - HTTP API

    private func handle(_ request: HTTPRequest, _ peer: Peer) {
        if let reason = guardRules.rejection(for: request) {
            return peer.respond(.json(APIError(.usage, reason), status: 403))
        }
        do {
            try route(request, peer)
        } catch let error as APIError {
            peer.respond(.json(error, status: 400))
        } catch {
            peer.respond(.json(APIError(.environment, "\(error)"), status: 400))
        }
    }

    private func route(_ request: HTTPRequest, _ peer: Peer) throws {
        let query = request.query
        let changing: Set = ["/api/mark", "/api/reset", "/api/delete", "/api/simulate", "/api/auto-wake", "/api/launch"]
        guard request.method == (changing.contains(request.path) ? "POST" : "GET") else {
            return peer.respond(.json(APIError(.usage, "method not allowed"), status: 405))
        }
        switch request.path {
        case "/":
            guard let page = options.page else { return peer.respond(.json(APIError(.usage, "not found"), status: 404)) }
            peer.respond(HTTPResponse(type: "text/html; charset=utf-8", body: Data(page(guardRules.token).utf8)))
        case "/wake-slot":
            guard let udid = query["udid"], let bundleId = query["bundleId"], let slot = query["slot"] else {
                throw APIError(.usage, "missing wake parameters")
            }
            peer.keepWaiting()
            engine.addWake(udid: udid, bundleId: bundleId, slot: slot, stamp: Int64(query["stamp"] ?? "") ?? 0, handle: peer)
        case "/api/status":
            peer.respond(.json(report()))
        case "/api/log":
            let everything = query["device"] == nil && query["bundleId"] == nil
            let domain = everything ? nil : try select(query, required: true)
            let events = engine.events(in: domain, after: Int(query["afterSeq"] ?? "") ?? 0, since: Double(query["since"] ?? "") ?? 0)
            peer.respond(.json(LogReport(events: events)))
        case "/api/mark":
            let domain = try select(query, required: true)!
            peer.respond(.json(ControlReport(ok: true, domain: domain.id, mark: engine.setMark(domain))))
        case "/api/reset":
            guard let domain = try select(query, required: false) else {
                return peer.respond(.json(ControlReport(ok: true)))
            }
            peer.respond(.json(ControlReport(ok: true, domain: domain.id, mark: engine.reset(domain))))
        case "/api/delete":
            let domain = try select(query, required: true)!
            guard engine.delete(domain) else {
                throw APIError(.environment, "session \(domain.id) is still in use; shut down both simulators first")
            }
            peer.respond(.json(ControlReport(ok: true, domain: domain.id)))
        case "/api/auto-wake":
            guard let on = ["on": true, "off": false][query["value"] ?? ""] else { throw APIError(.usage, "auto-wake expects on or off") }
            let domain = try select(query, required: true)!
            engine.setAutoWake(domain, on)
            peer.respond(.json(ControlReport(ok: true, domain: domain.id)))
        case "/api/simulate":
            let simulation: Simulation
            switch query["mode"] {
            case "online": simulation = .online
            case "offline": simulation = .offline
            case "delay":
                guard let ms = Int(query["ms"] ?? ""), ms > 0, ms <= 60_000 else { throw APIError(.usage, "delay expects 1 to 60000 milliseconds") }
                simulation = .delay(milliseconds: ms)
            default: throw APIError(.usage, "simulate expects online, offline or delay")
            }
            let domain = try select(query, required: true)!
            engine.setSimulation(domain, simulation)
            peer.respond(.json(ControlReport(ok: true, domain: domain.id)))
        case "/api/launch":
            guard let role = DeviceRole(rawValue: query["target"] ?? "") else { throw APIError(.usage, "wake expects phone or watch") }
            let domain = try select(query, required: true)!
            guard let pair = domain.pair else { throw APIError(.environment, "simulator is not paired") }
            let udid = role == .phone ? pair.phone : pair.watch, bundleId = engine.bundleId(domain, role), id = domain.id
            DispatchQueue.global().async { [queue] in
                let result = Simctl.run(on: udid, ["launch", udid, bundleId])
                queue.async {
                    result.status == 0 ? peer.respond(.json(ControlReport(ok: true, domain: id)))
                        : peer.respond(.json(APIError(.environment, "simctl launch failed: \(result.error)"), status: 400))
                }
            }
        case "/api/wait":
            guard let domain = try select(query, required: false) else {
                return peer.respond(.json(WaitReport(ok: false, reason: "environment", detail: "no app has connected to the relay")))
            }
            let filter = WaitFilter(path: query["path"], type: try value(query, "type"), direction: try value(query, "direction"),
                                    stage: try value(query, "stage"), allowRetry: query["allowRetry"] == "1")
            peer.waitId = engine.wait(domain, after: Int(query["afterSeq"] ?? ""), filter: filter) { [weak peer] outcome in
                peer?.waitId = nil
                switch outcome {
                case .success(let event): peer?.respond(.json(WaitReport(ok: true, event: event)))
                case .failed(let event): peer?.respond(.json(WaitReport(ok: false, reason: "delivery_failed", event: event)))
                case .environment(let detail): peer?.respond(.json(WaitReport(ok: false, reason: "environment", detail: detail)))
                }
            }
        case "/api/check":
            try check(query, peer)
        default:
            peer.respond(.json(APIError(.usage, "not found"), status: 404))
        }
    }

    private func value<T: RawRepresentable>(_ query: [String: String], _ key: String) throws -> T? where T.RawValue == String {
        guard let raw = query[key] else { return nil }
        guard let value = T(rawValue: raw) else { throw APIError(.usage, "invalid \(key): \(raw)") }
        return value
    }

    private func select(_ query: [String: String], required: Bool) throws -> Domain? {
        var candidates = engine.domains.values.filter { $0.pair != nil || $0.phone.link != nil || $0.watch.link != nil }
        if let device = query["device"] {
            candidates = candidates.filter { $0.pair?.contains(device) == true || $0.pairId == "unpaired-\(device)" }
        }
        if let bundleId = query["bundleId"] {
            candidates = candidates.filter { $0.companionBundleId == bundleId || $0.phone.bundleId == bundleId || $0.watch.bundleId == bundleId }
        }
        if candidates.count > 1 {
            let online = candidates.filter { $0.phone.link != nil || $0.watch.link != nil }
            if !online.isEmpty { candidates = online }
        }
        if candidates.count > 1 {
            throw APIError(.usage, "several sessions match; pass --device and --bundle-id: " + candidates.map(\.id).sorted().joined(separator: ", "))
        }
        if candidates.isEmpty, required { throw APIError(.environment, "no app has connected to the relay") }
        return candidates.first
    }

    // MARK: - Reports

    private func side(_ domain: Domain, _ role: DeviceRole) -> SideStatus {
        let side = domain.side(role)
        let udid = side.hello?.udid ?? domain.pair.map { role == .phone ? $0.phone : $0.watch }
        return SideStatus(udid: udid, name: udid.flatMap(resolver.deviceName), bundleId: engine.bundleId(domain, role),
                          connected: side.link != nil, active: engine.isAvailable(domain, role), reachable: engine.isReachable(domain, role),
                          debuggerAttached: engine.isDebugged(side),
                          queuedTransfers: side.items.filter { $0.state != .finished }.count,
                          wakeRequests: role == .phone ? side.wakes.count : nil)
    }

    private func status(_ domain: Domain) -> DomainStatus {
        DomainStatus(id: domain.id, pairId: domain.pairId, companionBundleId: domain.companionBundleId, paired: domain.pair != nil,
                     autoWake: domain.autoWake, simulation: domain.simulation.label, mark: domain.mark,
                     phone: side(domain, .phone), watch: side(domain, .watch))
    }

    private func report() -> StatusReport {
        StatusReport(service: RelayWire.service, protocolVersion: RelayWire.protocolVersion, build: options.build, lastSeq: engine.lastSeq,
                     pairSource: engine.pairTable.source,
                     pairs: engine.pairTable.pairs.map {
                         PairStatus(id: $0.id, phone: $0.phone, watch: $0.watch,
                                    phoneName: resolver.deviceName($0.phone), watchName: resolver.deviceName($0.watch))
                     },
                     domains: engine.domains.values.filter { $0.pair != nil || $0.phone.link != nil || $0.watch.link != nil }
                         .map(status).sorted { $0.id < $1.id },
                     rejected: engine.rejected)
    }

    private func check(_ query: [String: String], _ peer: Peer) throws {
        var required: [DeviceRole] = []
        for name in (query["require"] ?? "").split(separator: ",") {
            guard let role = DeviceRole(rawValue: String(name)) else { throw APIError(.usage, "invalid --require: \(name)") }
            required.append(role)
        }
        let domain = try select(query, required: false)
        var problems: [String] = []
        if engine.pairTable.pairs.isEmpty { problems.append("no active simulator pair found") }
        for client in engine.rejected where domain == nil || domain!.companionBundleId == client.companionBundleId
            && (query["device"] == nil || domain!.pair?.contains(client.udid) == true) {
            problems.append("\(client.bundleId): \(client.reason)")
        }
        if let domain {
            if domain.pair == nil { problems.append("simulator is not paired") }
            for role in required where !engine.isAvailable(domain, role) { problems.append("\(role.rawValue) app is not online") }
        } else if !required.isEmpty {
            problems.append("no app has connected to the relay")
        }
        guard let domain, let pair = domain.pair else {
            return peer.respond(.json(CheckReport(ok: problems.isEmpty, problems: problems, domain: domain.map(status))))
        }
        let missing = DeviceRole.allCases.filter { domain.side($0).link == nil }
            .map { ($0, $0 == .phone ? pair.phone : pair.watch, engine.bundleId(domain, $0)) }
        DispatchQueue.global().async { [queue, weak self] in
            let stray = missing.filter { Simctl.runningApps($0.1)?.contains($0.2) == true }.map(\.0)
            queue.async {
                guard let self else { return }
                for role in stray where domain.side(role).link == nil {
                    problems.append("\(role.rawValue) app is running but not connected to the relay; restart it")
                }
                peer.respond(.json(CheckReport(ok: problems.isEmpty, problems: problems, domain: self.status(domain))))
            }
        }
    }
}

private func isProcessTraced(_ pid: Int32) -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    return sysctl(&name, 4, &info, &size, nil, 0) == 0 && size > 0 && info.kp_proc.p_flag & P_TRACED != 0
}
