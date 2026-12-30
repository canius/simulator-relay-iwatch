import Foundation
import SimRelayWire

struct StoredContext: Codable {
    var id: String
    var payload: Data
    var undelivered: Bool
    var seq: Int
}

struct StoredItem: Codable {
    enum State: String, Codable { case uploading, ready, sending, finished }
    var id: String
    var type: PayloadType
    var path: String?
    var name: String?
    var size: Int64
    var created: Double
    var seq: Int
    var state: State
    var code: Int?
}

struct StoredSide: Codable {
    var bundleId: String?
    var installId: String?
    var context: StoredContext?
    var items: [StoredItem] = []
}

struct StoredDomain: Codable {
    var pairId: String
    var companionBundleId: String
    var mark: Int
    var autoWake: Bool
    var phone: StoredSide
    var watch: StoredSide
}

struct StoredState: Codable {
    var nextSeq = 1
    var domains: [StoredDomain] = []
}

final class Store {
    let directory: URL
    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var spool: URL { directory.appendingPathComponent("spool") }

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    func load() -> StoredState {
        guard let data = try? Data(contentsOf: stateURL) else { return StoredState() }
        return (try? JSONDecoder().decode(StoredState.self, from: data)) ?? StoredState()
    }

    func save(_ state: StoredState) {
        try? JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    func payloadURL(_ id: String) -> URL { spool.appendingPathComponent(safe(id) + ".payload") }
    func fileURL(_ id: String) -> URL { spool.appendingPathComponent(safe(id) + ".file") }

    func remove(_ id: String) {
        try? FileManager.default.removeItem(at: payloadURL(id))
        try? FileManager.default.removeItem(at: fileURL(id))
    }

    func removeOrphans(keeping ids: Set<String>) {
        let keep = Set(ids.map(safe))
        for url in (try? FileManager.default.contentsOfDirectory(at: spool, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(url.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func safe(_ id: String) -> String { String(id.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64)) }
}
