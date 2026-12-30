import Foundation
import SimRelayWire

public struct RelayEvent: Codable, Sendable, Equatable {
    public enum Direction: String, Codable, Sendable, CaseIterable {
        case phoneToWatch = "phone-to-watch"
        case watchToPhone = "watch-to-phone"

        public init(from role: DeviceRole) { self = role == .phone ? .phoneToWatch : .watchToPhone }
    }

    public enum Status: String, Codable, Sendable {
        case pending, queued, delivered, replied, failed, superseded, cancelled
    }

    public var seq: Int
    public var time: Double
    public var domain: String
    public var direction: Direction
    public var type: PayloadType
    public var path: String?
    public var bytes: Int
    public var expectsReply: Bool
    public var status: Status
    public var errorCode: Int?
    public var durationMs: Double?

    var isFinal: Bool {
        switch status {
        case .pending, .queued: return false
        case .delivered: return !expectsReply
        case .replied, .failed, .superseded, .cancelled: return true
        }
    }
}

public enum WaitStage: String, Codable, Sendable { case delivered, replied }

public struct WaitFilter: Sendable {
    public var path: String?
    public var type: PayloadType?
    public var direction: RelayEvent.Direction?
    public var stage: WaitStage?
    public var allowRetry: Bool

    public init(path: String? = nil, type: PayloadType? = nil, direction: RelayEvent.Direction? = nil,
                stage: WaitStage? = nil, allowRetry: Bool = false) {
        self.path = path
        self.type = type
        self.direction = direction
        self.stage = stage
        self.allowRetry = allowRetry
    }

    func matches(_ event: RelayEvent) -> Bool {
        (path == nil || event.path == path) && (type == nil || event.type == type)
            && (direction == nil || event.direction == direction)
    }

    func evaluate(_ events: [RelayEvent]) -> WaitOutcome? {
        for event in events where matches(event) {
            switch event.status {
            case .replied: return .success(event)
            case .delivered where (stage ?? (event.expectsReply ? .replied : .delivered)) == .delivered: return .success(event)
            case .failed where !allowRetry: return .failed(event)
            default: continue
            }
        }
        return nil
    }
}

public enum WaitOutcome: Sendable, Equatable {
    case success(RelayEvent)
    case failed(RelayEvent)
    case environment(String)
}
