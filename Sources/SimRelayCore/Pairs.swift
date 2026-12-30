import Foundation

public struct DevicePair: Codable, Hashable, Sendable {
    public var id: String
    public var phone: String
    public var watch: String

    public init(id: String, phone: String, watch: String) {
        self.id = id
        self.phone = phone
        self.watch = watch
    }

    public func contains(_ udid: String) -> Bool { phone == udid || watch == udid }
}

public struct PairTable: Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case deviceSet, simctl, unavailable }
    public var pairs: [DevicePair]
    public var source: Source

    public init(pairs: [DevicePair], source: Source) {
        self.pairs = pairs
        self.source = source
    }

    public func pair(containing udid: String) -> DevicePair? { pairs.first { $0.contains(udid) } }

    public static func parseDeviceSet(_ data: Data) -> [DevicePair]? {
        guard let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let raw = root["DevicePairs"] as? [String: Any] else { return nil }
        var pairs: [DevicePair] = []
        for (id, value) in raw {
            guard let entry = value as? [String: Any], let phone = entry["companion"] as? String,
                  let watch = entry["gizmo"] as? String, let active = entry["active"] as? Bool else { return nil }
            if active { pairs.append(DevicePair(id: id, phone: phone, watch: watch)) }
        }
        return pairs.sorted { $0.id < $1.id }
    }

    public static func parseSimctl(_ data: Data) -> [DevicePair]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = root["pairs"] as? [String: [String: Any]] else { return nil }
        return raw.compactMap { id, entry in
            guard let phone = (entry["phone"] as? [String: Any])?["udid"] as? String,
                  let watch = (entry["watch"] as? [String: Any])?["udid"] as? String,
                  let state = entry["state"] as? String, state.hasPrefix("(active") else { return nil }
            return DevicePair(id: id, phone: phone, watch: watch)
        }.sorted { $0.id < $1.id }
    }
}

public final class PairResolver {
    private let developer = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer")
    private var sources: [DispatchSourceFileSystemObject] = []

    public init() {}

    private var devices: URL { developer.appendingPathComponent("CoreSimulator/Devices") }

    public func load() -> PairTable {
        var table = loadDevices()
        if let data = try? Data(contentsOf: Simctl.testDevices.appendingPathComponent("device_set.plist")) {
            table.pairs += PairTable.parseDeviceSet(data) ?? []
        }
        return table
    }

    private func loadDevices() -> PairTable {
        if let data = try? Data(contentsOf: devices.appendingPathComponent("device_set.plist")),
           let pairs = PairTable.parseDeviceSet(data) {
            return PairTable(pairs: pairs, source: .deviceSet)
        }
        if let data = Simctl.run(["list", "pairs", "-j"], timeout: 15).output, let pairs = PairTable.parseSimctl(data) {
            return PairTable(pairs: pairs, source: .simctl)
        }
        return PairTable(pairs: [], source: .unavailable)
    }

    public func deviceName(_ udid: String) -> String? {
        let directory = Simctl.isTestClone(udid) ? Simctl.testDevices : devices
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("\(udid)/device.plist")),
              let root = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
        return root["name"] as? String
    }

    public func watch(on queue: DispatchQueue, change: @escaping () -> Void) {
        for directory in [devices, Simctl.testDevices] {
            let fd = open(directory.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            source.setEventHandler(handler: change)
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }
}
