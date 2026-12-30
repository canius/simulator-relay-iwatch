import Foundation
@testable import SimRelayCore
import SimRelayWire
import Testing

@Suite(.serialized) struct ServerTests {
    final class App {
        let queue = DispatchQueue(label: "app")
        private var connection: RelayConnection!
        private let condition = NSCondition()
        private var events: [RelayConnectionEvent] = []

        init(port: UInt16, hello: Hello? = nil) {
            connection = RelayConnection(port: port, queue: queue) { [weak self] event in
                guard let self else { return }
                if case .ready = event, let hello {
                    self.connection.send(Frame(FrameHeader(.hello).with { $0.hello = hello }))
                    self.connection.send(Frame(FrameHeader(.state).with { $0.active = true }))
                }
                self.condition.withLock { self.events.append(event); self.condition.broadcast() }
            }
            connection.start()
        }

        func send(_ frame: Frame) { connection.send(frame) }
        func close() { connection.cancel() }

        func wait<T>(_ pick: (RelayConnectionEvent) -> T?) -> T? {
            condition.lock()
            defer { condition.unlock() }
            let limit = Date().addingTimeInterval(5)
            while true {
                if let match = events.lazy.compactMap(pick).first { return match }
                if !condition.wait(until: limit) { return nil }
            }
        }

        func frame(_ kind: FrameKind) -> Frame? {
            wait { if case .frame(let frame) = $0, frame.header.kind == kind { return frame }; return nil }
        }
    }

    static func server(_ port: UInt16) throws -> (RelayServer, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sim-relay-server-\(UUID().uuidString)")
        var options = ServerOptions(port: port, stateDirectory: directory, build: "test")
        options.wakeKeepAlive = 0.05
        options.pairs = { PairTable(pairs: [pairA], source: .deviceSet) }
        let server = try RelayServer(options: options)
        server.start(sockets: try ListeningSockets.bind(port: port))
        return (server, directory)
    }

    static func hello(_ role: DeviceRole) -> Hello {
        Hello(udid: role == .phone ? "PHONE-A" : "WATCH-A", role: role, bundleId: role == .phone ? "com.demo" : "com.demo.watchkitapp",
              companionBundleId: "com.demo", instanceId: UUID().uuidString, installId: role.rawValue, debuggerAttached: false)
    }

    @Test func appsTalkOverRealSocketsAndWakeRequestIsHeld() async throws {
        let port: UInt16 = 47861
        let (server, directory) = try Self.server(port)
        defer { server.stop(); try? FileManager.default.removeItem(at: directory) }
        let watch = App(port: port, hello: Self.hello(.watch))
        #expect(watch.frame(.welcome)?.header.reachable == false)

        var request = URLRequest(url: URL(string: "http://localhost:\(port)/wake-slot?udid=PHONE-A&bundleId=com.demo&slot=0")!)
        request.setValue("sdk", forHTTPHeaderField: RelayWire.clientHeader)
        async let woken = URLSession.shared.data(for: request)
        #expect(watch.wait { if case .frame(let f) = $0, f.header.kind == .peer, f.header.reachable == true { return true }; return nil } == true)
        try await Task.sleep(for: .milliseconds(200))
        watch.send(Frame(FrameHeader(.message, id: "m1", type: .message, path: "/a").with { $0.expectsReply = true }, Data("q".utf8)))
        #expect(String(decoding: try await woken.0, as: UTF8.self) == "wake")

        let phone = App(port: port, hello: Self.hello(.phone))
        #expect(phone.frame(.message)?.payload == Data("q".utf8))
        phone.send(Frame(FrameHeader(.ack, id: "m1")))
        phone.send(Frame(FrameHeader(.reply, id: "m1"), Data("a".utf8)))
        #expect(watch.frame(.reply)?.payload == Data("a".utf8))
        phone.close(); watch.close()
    }

    @Test func refusedAndForeignServicesAreDistinguished() throws {
        let refused = App(port: 47862)
        #expect(refused.wait { if case .refused = $0 { return true }; return nil } == true)

        let sockets = try ListeningSockets.bind(port: 47863)
        defer { sockets.forEach { close($0) } }
        for fd in sockets {
            Thread.detachNewThread {
                let client = accept(fd, nil, nil)
                if client >= 0 { _ = "HTTP/1.1 400 Bad\r\n\r\n".withCString { write(client, $0, strlen($0)) }; sleep(1); close(client) }
            }
        }
        let foreign = App(port: 47863)
        #expect(foreign.wait { if case .foreignService = $0 { return true }; return nil } == true)
    }
}
