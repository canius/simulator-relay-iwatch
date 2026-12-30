#if DEBUG && targetEnvironment(simulator) && os(iOS)
import Foundation
import SimRelayWire

final class WakeRequests: NSObject, URLSessionDownloadDelegate {
    private static let prefix = "dev.simrelay.wake."
    private static let count = 8
    private static let lock = NSLock()
    private static var completions: [String: () -> Void] = [:]

    private let port: UInt16
    private let udid: String
    private let queue = DispatchQueue(label: "dev.simrelay.wake")
    private var sessions: [URLSession] = []
    private var created: [Int: Date] = [:]
    private let onWake: () -> Void

    init(port: UInt16, udid: String, onWake: @escaping () -> Void) {
        self.onWake = onWake
        self.port = port
        self.udid = udid
        super.init()
        for slot in 0 ..< Self.count {
            let configuration = URLSessionConfiguration.background(withIdentifier: Self.prefix + String(slot))
            configuration.isDiscretionary = false
            configuration.sessionSendsLaunchEvents = true
            configuration.timeoutIntervalForRequest = 86_400
            configuration.timeoutIntervalForResource = 604_800
            configuration.connectionProxyDictionary = [:]
            sessions.append(URLSession(configuration: configuration, delegate: self, delegateQueue: nil))
        }
    }

    static func handle(_ identifier: String, _ completion: @escaping () -> Void) -> Bool {
        guard identifier.hasPrefix(prefix) else { return false }
        lock.withLock { completions[identifier] = completion }
        return true
    }

    static func finishEvents() {
        let handlers = lock.withLock { () -> [() -> Void] in
            defer { completions = [:] }
            return Array(completions.values)
        }
        DispatchQueue.main.async { handlers.forEach { $0() } }
    }

    func replenish() {
        for slot in sessions.indices { ensure(slot) }
    }

    func rebuild(except held: Set<String>) {
        for slot in sessions.indices { ensure(slot, renew: !held.contains(String(slot))) }
    }

    private func ensure(_ slot: Int, renew: Bool = false) {
        queue.async { [self] in
            let session = sessions[slot], loaded = DispatchSemaphore(value: 0)
            var live: [URLSessionTask] = []
            session.getAllTasks { tasks in
                live = tasks.filter { $0.state == .running || $0.state == .suspended }
                loaded.signal()
            }
            loaded.wait()
            let recent = created[slot].map { Date().timeIntervalSince($0) < 5 } ?? false
            if live.count == 1, !renew || recent { return }
            live.forEach { $0.cancel() }
            created[slot] = Date()
            request(slot, session)
        }
    }

    private func request(_ slot: Int, _ session: URLSession) {
        var url = URLComponents(string: "http://localhost:\(port)/wake-slot")!
        url.queryItems = [.init(name: "udid", value: udid), .init(name: "bundleId", value: Bundle.main.bundleIdentifier),
                          .init(name: "slot", value: String(slot)),
                          .init(name: "stamp", value: String(Int64(Date().timeIntervalSince1970 * 1000)))]
        var request = URLRequest(url: url.url!)
        request.setValue("sdk", forHTTPHeaderField: RelayWire.clientHeader)
        session.downloadTask(with: request).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let body = try? Data(contentsOf: location), body.suffix(RelayWire.wakeToken.utf8.count) == Data(RelayWire.wakeToken.utf8) { onWake() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error as? URLError, error.code == .cancelled { return }
        guard let slot = sessions.firstIndex(of: session) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + (error == nil ? 0 : 5)) { [weak self] in
            self?.ensure(slot)
        }
    }
}
#endif
