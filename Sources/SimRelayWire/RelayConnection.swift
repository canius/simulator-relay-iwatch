#if os(macOS) || (DEBUG && targetEnvironment(simulator))
import Foundation
import Network

public enum RelayConnectionEvent {
    case refused
    case foreignService
    case ready
    case frame(Frame)
    case closed
}

public final class RelayConnection {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: (RelayConnectionEvent) -> Void
    private var decoder = FrameDecoder()
    private var prefix = Data()
    private var identified = false
    private var finished = false

    public init(port: UInt16, queue: DispatchQueue, handler: @escaping (RelayConnectionEvent) -> Void) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: "localhost", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp))
        self.queue = queue
        self.handler = handler
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
        connection.start(queue: queue)
    }

    public func send(_ frame: Frame, completion: (() -> Void)? = nil) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { _ in completion?() })
    }

    public func cancel() {
        finished = true
        connection.cancel()
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            connection.send(content: RelayWire.preface, completion: .contentProcessed { _ in })
            receive()
        case .waiting(let error), .failed(let error):
            if case .posix(.ECONNREFUSED) = error { finish(.refused) } else { finish(.closed) }
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data { self.consume(data) }
            if self.finished { return }
            if done || error != nil { self.finish(.closed) } else { self.receive() }
        }
    }

    private func consume(_ data: Data) {
        var data = data
        if !identified {
            prefix.append(data)
            let count = min(prefix.count, RelayWire.preface.count)
            guard prefix.prefix(count) == RelayWire.preface.prefix(count) else { return finish(.foreignService) }
            guard count == RelayWire.preface.count else { return }
            identified = true
            data = Data(prefix.dropFirst(count))
            handler(.ready)
        }
        decoder.append(data)
        do {
            while !finished, let frame = try decoder.next() { handler(.frame(frame)) }
        } catch {
            finish(.closed)
        }
    }

    private func finish(_ event: RelayConnectionEvent) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        handler(event)
    }
}
#endif
