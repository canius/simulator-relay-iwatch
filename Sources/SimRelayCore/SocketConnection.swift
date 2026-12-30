import Foundation

final class SocketConnection {
    private let fd: Int32
    private let queue: DispatchQueue
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var writerRunning = false
    private var pending: [(data: Data, completion: (() -> Void)?)] = []
    private var offset = 0
    private var closing = false
    private(set) var closed = false
    var onData: ((Data) -> Void)?
    var onClose: (() -> Void)?

    init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    func start() {
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        let group = DispatchGroup()
        group.enter(); group.enter()
        reader.setEventHandler { [weak self] in self?.read() }
        writer.setEventHandler { [weak self] in self?.flush() }
        reader.setCancelHandler { group.leave() }
        writer.setCancelHandler { group.leave() }
        group.notify(queue: queue) { [fd] in Darwin.close(fd) }
        self.reader = reader
        self.writer = writer
        reader.resume()
    }

    func send(_ data: Data, completion: (() -> Void)? = nil) {
        guard !closed, !closing else { return }
        pending.append((data, completion))
        flush()
    }

    func closeAfterWrites() {
        closing = true
        if pending.isEmpty { close() }
    }

    func close() {
        guard !closed else { return }
        closed = true
        pending = []
        reader?.cancel()
        if !writerRunning { writer?.resume() }
        writer?.cancel()
        let handler = onClose
        onClose = nil
        onData = nil
        handler?()
    }

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count > 0 {
            onData?(Data(buffer[0 ..< count]))
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            close()
        }
    }

    private func flush() {
        while let first = pending.first {
            let count = first.data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, first.data.count - offset) }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { return setWriter(running: true) }
                return close()
            }
            offset += count
            if offset == first.data.count {
                offset = 0
                pending.removeFirst()
                first.completion?()
                if closed { return }
            }
        }
        setWriter(running: false)
        if closing { close() }
    }

    private func setWriter(running: Bool) {
        guard running != writerRunning, !closed else { return }
        writerRunning = running
        running ? writer?.resume() : writer?.suspend()
    }
}

public enum ListenError: Error, CustomStringConvertible {
    case failed(String)
    public var description: String { if case .failed(let text) = self { return text }; return "" }
}

public enum ListeningSockets {
    public static func bind(port: UInt16) throws -> [Int32] {
        [try bindV4(port), try bindV6(port)]
    }

    private static func open(_ family: Int32) throws -> Int32 {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ListenError.failed("socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    private static func finish(_ fd: Int32, _ result: Int32, _ port: UInt16) throws -> Int32 {
        guard result == 0, listen(fd, 128) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ListenError.failed("cannot listen on port \(port): \(message)")
        }
        return fd
    }

    private static func bindV4(_ port: UInt16) throws -> Int32 {
        let fd = try open(AF_INET)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return try finish(fd, result, port)
    }

    private static func bindV6(_ port: UInt16) throws -> Int32 {
        let fd = try open(AF_INET6)
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        return try finish(fd, result, port)
    }
}
