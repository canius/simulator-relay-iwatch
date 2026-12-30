import Foundation
import SimRelayWire
import Testing

@Suite struct WireTests {
    @Test func framesSurviveArbitrarySplits() throws {
        let frames = [Frame(FrameHeader(.message, id: "1", type: .message, path: "/a"), Data(repeating: 7, count: 500)), Frame(FrameHeader(.reset))]
        let bytes = frames.reduce(Data()) { $0 + $1.encoded() }
        var decoder = FrameDecoder(), out: [Frame] = []
        for start in stride(from: 0, to: bytes.count, by: 3) {
            decoder.append(bytes.subdata(in: start ..< min(start + 3, bytes.count)))
            while let frame = try decoder.next() { out.append(frame) }
        }
        #expect(out == frames)
    }

    @Test func malformedFrameThrows() {
        var decoder = FrameDecoder()
        decoder.append(Data(repeating: 0xFF, count: 16))
        #expect(throws: FrameError.self) { try decoder.next() }
    }

    @Test func plistTypesRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 5)
        let decoded = PayloadCodec.decode(try PayloadCodec.encode(["d": Data([1, 2]), "t": date, "n": [1, 2.5, true]], as: .message))
        #expect(decoded["d"] as? Data == Data([1, 2]))
        #expect(decoded["t"] as? Date == date)
        #expect((decoded["n"] as? [Any])?.count == 3)
    }

    @Test func unsupportedTypesAreRejected() {
        #expect(throws: PayloadError.unsupportedTypes) { try PayloadCodec.encode(["x": NSNull()], as: .message) }
        #expect(throws: PayloadError.unsupportedTypes) { try PayloadCodec.encode(["x": URL(string: "a:b")!], as: .context) }
    }

    @Test(arguments: [(PayloadType.message, 65_536), (.messageData, 65_536), (.userInfo, 65_536), (.context, 262_144)])
    func sizeLimits(type: PayloadType, limit: Int) throws {
        try PayloadCodec.checkSize(limit, as: type)
        #expect(throws: PayloadError.tooLarge) { try PayloadCodec.checkSize(limit + 1, as: type) }
    }

    @Test func compressiblePayloadsAreMeasuredCompressed() throws {
        #expect(try PayloadCodec.encode(["x": Data(count: 1_000_000)], as: .message).count > 1_000_000)
        #expect(throws: PayloadError.tooLarge) {
            try PayloadCodec.encode(["x": Data((0 ..< 66_000).map { _ in UInt8.random(in: 0 ... 255) })], as: .message)
        }
    }
}
