import Foundation
@testable import SimRelayCore
import SimRelayWire

final class ManualScheduler: RelayScheduler {
    var now = 1000.0
    private var items: [(at: Double, order: Int, item: DispatchWorkItem)] = []
    private var order = 0

    func after(_ seconds: Double, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        order += 1
        items.append((now + seconds, order, item))
        return item
    }

    func advance(_ seconds: Double) {
        let end = now + seconds
        while let next = items.filter({ $0.at <= end }).min(by: { ($0.at, $0.order) < ($1.at, $1.order) }) {
            items.removeAll { $0.order == next.order }
            now = max(now, next.at)
            if !next.item.isCancelled { next.item.perform() }
        }
        now = end
    }
}

final class FakeLink: EndpointLink {
    var frames: [Frame] = []
    var closed = false
    func send(_ frame: Frame, completion: (() -> Void)?) { frames.append(frame); completion?() }
    func close() { closed = true }
    func all(_ kind: FrameKind) -> [Frame] { frames.filter { $0.header.kind == kind } }
    func last(_ kind: FrameKind) -> Frame? { all(kind).last }
}

final class FakeWake: WakeHandle {
    var fired = false
    var discarded = false
    func fire() { fired = true }
    func discard() { discarded = true }
}

let pairA = DevicePair(id: "PAIR-A", phone: "PHONE-A", watch: "WATCH-A")
let pairB = DevicePair(id: "PAIR-B", phone: "PHONE-B", watch: "WATCH-B")

final class Bench {
    let scheduler = ManualScheduler()
    let directory: URL
    var table = PairTable(pairs: [pairA, pairB], source: .deviceSet)
    var traced: Set<Int32> = []
    var dead: Set<Int32> = []
    private(set) var engine: RelayEngine!

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sim-relay-tests-\(UUID().uuidString)")
        try restart()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func restart() throws {
        engine?.flush()
        engine = try RelayEngine(scheduler: scheduler, directory: directory, reloadPairs: { [unowned self] in self.table },
                                 isTestClone: { $0.hasPrefix("CLONE") }, isTraced: { [unowned self] in self.traced.contains($0) },
                                 isAlive: { [unowned self] in !self.dead.contains($0) })
    }

    func hello(_ role: DeviceRole, pair: DevicePair = pairA, app: String = "com.demo", version: Int = RelayWire.protocolVersion,
               install: String = "install-1", debugger: Bool = false, pid: Int32? = nil, udid: String? = nil) -> Hello {
        Hello(protocolVersion: version, udid: udid ?? (role == .phone ? pair.phone : pair.watch), role: role,
              bundleId: role == .phone ? app : app + ".watchkitapp", companionBundleId: app,
              instanceId: UUID().uuidString, installId: install, debuggerAttached: debugger, pid: pid)
    }

    @discardableResult
    func connect(_ hello: Hello, active: Bool = true) -> FakeLink {
        let link = FakeLink()
        engine.attach(link, hello: hello)
        if active { state(link, true) }
        return link
    }

    func state(_ link: FakeLink, _ active: Bool, lease: Double? = nil) {
        engine.receive(Frame(FrameHeader(.state).with { $0.active = active; $0.lease = lease }), from: link)
    }

    func expired(_ link: FakeLink, _ id: String) {
        engine.receive(Frame(FrameHeader(.state, id: id).with { $0.active = true }), from: link)
    }

    func message(_ link: FakeLink, _ id: String, path: String? = nil, reply: Bool = false) {
        engine.receive(Frame(FrameHeader(.message, id: id, type: .message, path: path).with { $0.expectsReply = reply }, Data("hi".utf8)), from: link)
    }

    func frame(_ link: FakeLink, _ kind: FrameKind, _ id: String, _ payload: Data = Data()) {
        engine.receive(Frame(FrameHeader(kind, id: id), payload), from: link)
    }

    func domain(_ pair: DevicePair = pairA, app: String = "com.demo") -> Domain { engine.domains["\(pair.id)/\(app)"]! }
    func event(_ index: Int = 0, _ pair: DevicePair = pairA) -> RelayEvent { engine.events(in: domain(pair))[index] }
}
