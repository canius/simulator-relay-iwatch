#if os(macOS) || (DEBUG && targetEnvironment(simulator))
import Foundation

public enum RelayWire {
    public static let service = "sim-relay"
    public static let protocolVersion = 1
    public static let defaultPort: UInt16 = 47831
    public static let portEnvironmentKey = "SIM_RELAY_PORT"
    public static let clientHeader = "X-Sim-Relay-Client"
    public static let wakeToken = "wake"
    public static let preface = Data("SIMRELAY\n".utf8)
    public static let fileChunkSize = 256 * 1024
    static let maxHeaderLength = 1 << 20
    static let maxPayloadLength = 1 << 24
}

public enum DeviceRole: String, Codable, Sendable, CaseIterable {
    case phone, watch
    public var peer: DeviceRole { self == .phone ? .watch : .phone }
}

public enum PayloadType: String, Codable, Sendable, CaseIterable {
    case message, messageData, context, userInfo, file

    public var sizeLimit: Int? {
        switch self {
        case .message, .messageData, .userInfo: return 65_536
        case .context: return 262_144
        case .file: return nil
        }
    }
}

public enum RelayErrorCode {
    public static let notReachable = 7007
    public static let messageReplyFailed = 7011
    public static let messageReplyTimedOut = 7012
    public static let deliveryFailed = 7014
    public static let transferTimedOut = 7017
}

public struct Hello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var udid: String
    public var role: DeviceRole
    public var bundleId: String
    public var companionBundleId: String
    public var instanceId: String
    public var installId: String
    public var debuggerAttached: Bool
    public var pid: Int32?

    public init(protocolVersion: Int = RelayWire.protocolVersion, udid: String, role: DeviceRole, bundleId: String,
                companionBundleId: String, instanceId: String, installId: String, debuggerAttached: Bool, pid: Int32? = nil) {
        self.protocolVersion = protocolVersion
        self.udid = udid
        self.role = role
        self.bundleId = bundleId
        self.companionBundleId = companionBundleId
        self.instanceId = instanceId
        self.installId = installId
        self.debuggerAttached = debuggerAttached
        self.pid = pid
    }
}

public enum FrameKind: String, Codable, Sendable {
    case hello, welcome, reject, kicked
    case state, peer
    case message, ack, reply, result
    case context, reset
    case userInfo, accepted, cancel, finished, finishedAck, outstanding
    case fileBegin, fileChunk, fileEnd
    case launchPeer
}

public struct FrameHeader: Codable, Sendable, Equatable {
    public var kind: FrameKind
    public var id: String?
    public var type: PayloadType?
    public var path: String?
    public var expectsReply: Bool?
    public var deadline: Double?
    public var code: Int?
    public var text: String?
    public var active: Bool?
    public var lease: Double?
    public var paired: Bool?
    public var reachable: Bool?
    public var hello: Hello?
    public var name: String?
    public var size: Int64?
    public var heldSlots: [String]?

    public init(_ kind: FrameKind, id: String? = nil, type: PayloadType? = nil, path: String? = nil) {
        self.kind = kind
        self.id = id
        self.type = type
        self.path = path
    }

    public func with(_ change: (inout FrameHeader) -> Void) -> FrameHeader {
        var copy = self
        change(&copy)
        return copy
    }
}

public struct Frame: Sendable, Equatable {
    public var header: FrameHeader
    public var payload: Data

    public init(_ header: FrameHeader, _ payload: Data = Data()) {
        self.header = header
        self.payload = payload
    }

    public func encoded() -> Data {
        let head = try! JSONEncoder().encode(header)
        var out = Data(capacity: 8 + head.count + payload.count)
        out.append(bigEndian: UInt32(head.count))
        out.append(bigEndian: UInt32(payload.count))
        out.append(head)
        out.append(payload)
        return out
    }
}

public enum FrameError: Error { case malformed }

public struct FrameDecoder {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) { buffer.append(data) }

    public mutating func next() throws -> Frame? {
        guard buffer.count >= 8 else { return nil }
        let head = Int(buffer.bigEndianUInt32(at: 0))
        let body = Int(buffer.bigEndianUInt32(at: 4))
        guard head > 0, head <= RelayWire.maxHeaderLength, body <= RelayWire.maxPayloadLength else { throw FrameError.malformed }
        guard buffer.count >= 8 + head + body else { return nil }
        let start = buffer.startIndex
        let headerData = buffer.subdata(in: start + 8 ..< start + 8 + head)
        let payload = buffer.subdata(in: start + 8 + head ..< start + 8 + head + body)
        buffer = Data(buffer.dropFirst(8 + head + body))
        guard let header = try? JSONDecoder().decode(FrameHeader.self, from: headerData) else { throw FrameError.malformed }
        return Frame(header, payload)
    }
}

extension Data {
    mutating func append(bigEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func bigEndianUInt32(at offset: Int) -> UInt32 {
        self[startIndex + offset ..< startIndex + offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
#endif
