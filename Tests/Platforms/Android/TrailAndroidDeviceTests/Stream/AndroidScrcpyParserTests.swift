import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

@Suite("Android scrcpy parser")
struct AndroidScrcpyParserTests {
    @Test("Parses fragmented metadata, rotation and H264 packet kinds")
    func fragmentedStream() throws {
        let wire = Self.metadata(name: "Pixel")
            + Self.session(width: 1_080, height: 2_400)
            + Self.packet(flag: 0x40, timestamp: 7, payload: Data([0, 0, 0, 1, 0x67]))
            + Self.packet(flag: 0x20, timestamp: 8, payload: Data([0, 0, 0, 1, 0x65]))
            + Self.session(width: 2_400, height: 1_080)
            + Self.packet(flag: 0, timestamp: 9, payload: Data([0, 0, 0, 1, 0x41]))
        var parser = try AndroidScrcpyParser()
        var events: [AndroidScrcpyParserEvent] = []
        for byte in wire {
            events += try parser.feed(Data([byte]))
        }

        #expect(events.count == 6)
        #expect(events[0] == .metadata(.init(deviceName: "Pixel", codec: .h264)))
        #expect(events[1] == .session(try .init(pixelWidth: 1_080, pixelHeight: 2_400)))
        guard case let .video(configuration) = events[2],
              case let .video(keyframe) = events[3],
              case let .video(delta) = events[5]
        else {
            Issue.record("Expected three video packets")
            return
        }
        #expect(configuration.kind == .configuration)
        #expect(configuration.presentationTimestamp == 7)
        #expect(keyframe.kind == .keyframe)
        #expect(delta.kind == .delta)
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("Rejects announced payload before retaining it")
    func rejectsOversizedPayload() throws {
        var parser = try AndroidScrcpyParser(
            limits: .init(maximumPayloadBytes: 8, maximumBufferedBytes: 128)
        )
        _ = try parser.feed(Self.metadata(name: "Pixel"))
        #expect(throws: AndroidScrcpyProtocolError.self) {
            _ = try parser.feed(Self.header(flag: 0, timestamp: 1, size: 9))
        }
    }

    @Test("Retained partial bytes have a hard bound")
    func boundedRetention() throws {
        var parser = try AndroidScrcpyParser(
            limits: .init(maximumPayloadBytes: 64, maximumBufferedBytes: 68)
        )
        #expect(throws: AndroidScrcpyProtocolError.self) {
            _ = try parser.feed(Data(repeating: 1, count: 69))
        }
        #expect(parser.bufferedByteCount == 0)
    }

    private static func metadata(name: String) -> Data {
        var result = Data(name.utf8)
        result.append(Data(repeating: 0, count: 64 - result.count))
        result.append(Data("h264".utf8))
        return result
    }

    private static func session(width: UInt32, height: UInt32) -> Data {
        var result = Data([0x80, 0, 0, 0])
        append(width, to: &result)
        append(height, to: &result)
        return result
    }

    private static func packet(flag: UInt8, timestamp: UInt64, payload: Data) -> Data {
        header(flag: flag, timestamp: timestamp, size: UInt32(payload.count)) + payload
    }

    private static func header(flag: UInt8, timestamp: UInt64, size: UInt32) -> Data {
        var value = timestamp
        if flag == 0x40 { value |= 0x4000_0000_0000_0000 }
        if flag == 0x20 { value |= 0x2000_0000_0000_0000 }
        var result = Data()
        for shift in stride(from: 56, through: 0, by: -8) {
            result.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
        append(size, to: &result)
        return result
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
