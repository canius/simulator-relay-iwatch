#if os(macOS) || (DEBUG && targetEnvironment(simulator))
import Compression
import Foundation

public enum PayloadError: Error, Equatable {
    case unsupportedTypes
    case tooLarge
}

public enum PayloadCodec {
    public static func encode(_ dictionary: [String: Any], as type: PayloadType) throws -> Data {
        guard PropertyListSerialization.propertyList(dictionary, isValidFor: .binary),
              let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
        else { throw PayloadError.unsupportedTypes }
        if let limit = type.sizeLimit, data.count > limit { try checkSize(compressedSize(data), as: type) }
        return data
    }

    // WCSession compares the LZ4-compressed size of dictionaries with its limits, not the encoded size.
    private static func compressedSize(_ data: Data) -> Int {
        var output = [UInt8](repeating: 0, count: data.count)
        let count = data.withUnsafeBytes {
            compression_encode_buffer(&output, output.count, $0.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_LZ4_RAW)
        }
        return count == 0 ? data.count : count
    }

    public static func checkSize(_ size: Int, as type: PayloadType) throws {
        if let limit = type.sizeLimit, size > limit { throw PayloadError.tooLarge }
    }

    public static func decode(_ data: Data) -> [String: Any] {
        guard !data.isEmpty else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }
}

public struct WelcomeState: Codable, Sendable, Equatable {
    public var sentContext: Data?
    public var receivedContext: Data?

    public init(sentContext: Data?, receivedContext: Data?) {
        self.sentContext = sentContext
        self.receivedContext = receivedContext
    }

    public func encoded() -> Data { try! PropertyListEncoder().encode(self) }
    public static func decode(_ data: Data) -> WelcomeState? { try? PropertyListDecoder().decode(WelcomeState.self, from: data) }
}
#endif
