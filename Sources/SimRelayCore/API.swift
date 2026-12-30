import Foundation
import SimRelayWire

public struct APIError: Codable, Error, Sendable {
    public enum Kind: String, Codable, Sendable { case usage, environment }
    public var kind: Kind
    public var error: String

    public init(_ kind: Kind, _ error: String) {
        self.kind = kind
        self.error = error
    }
}

public struct SideStatus: Codable, Sendable {
    public var udid: String?
    public var name: String?
    public var bundleId: String
    public var connected: Bool
    public var active: Bool
    public var reachable: Bool
    public var debuggerAttached: Bool
    public var queuedTransfers: Int
    public var wakeRequests: Int?
}

public struct DomainStatus: Codable, Sendable {
    public var id: String
    public var pairId: String
    public var companionBundleId: String
    public var paired: Bool
    public var autoWake: Bool
    public var simulation: String
    public var mark: Int
    public var phone: SideStatus
    public var watch: SideStatus
    public var online: Bool { phone.connected || watch.connected }
}

public struct PairStatus: Codable, Sendable {
    public var id: String
    public var phone: String
    public var watch: String
    public var phoneName: String?
    public var watchName: String?
}

public struct StatusReport: Codable, Sendable {
    public var service: String
    public var protocolVersion: Int
    public var build: String
    public var lastSeq: Int
    public var pairSource: PairTable.Source
    public var pairs: [PairStatus]
    public var domains: [DomainStatus]
    public var rejected: [RejectedClient]
}

public struct CheckReport: Codable, Sendable {
    public var ok: Bool
    public var problems: [String]
    public var domain: DomainStatus?
}

public struct ControlReport: Codable, Sendable {
    public var ok: Bool
    public var domain: String?
    public var mark: Int?

    public init(ok: Bool, domain: String? = nil, mark: Int? = nil) {
        self.ok = ok
        self.domain = domain
        self.mark = mark
    }
}

public struct WaitReport: Codable, Sendable {
    public var ok: Bool
    public var reason: String?
    public var detail: String?
    public var event: RelayEvent?

    public init(ok: Bool, reason: String? = nil, detail: String? = nil, event: RelayEvent? = nil) {
        self.ok = ok
        self.reason = reason
        self.detail = detail
        self.event = event
    }
}

public struct LogReport: Codable, Sendable {
    public var events: [RelayEvent]
}
