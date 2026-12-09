import Foundation
import Testing
@testable import TrailClient

@Suite("TrailClient TRS1 binary codec")
struct ScreenStreamBinaryCodecTests {
    @Test("TRS1 round-trips every v1 chunk kind", arguments: StreamWireVariant.allCases)
    func roundTrip(variant: StreamWireVariant) throws {
        let chunk = try sampleChunk(variant: variant)

        let encoded = try ScreenStreamBinaryCodec.encode(chunk)
        let decoded = try ScreenStreamBinaryCodec.decode(encoded)

        #expect(decoded == chunk)
        #expect(encoded.count == ScreenStreamBinaryLimits.headerBytes + chunk.payload.count)
    }

    @Test("TRS1 carries the epoch's content rotation in flag 2", arguments: 0 ... 3)
    func contentRotation(turns: Int) throws {
        let chunk = try EncodedScreenChunk(
            kind: .keyframe,
            codec: .h264,
            format: .avcc,
            epoch: ScreenStreamEpoch(rawValue: 9),
            sequence: 42,
            capturedAtMonotonicNanoseconds: 1_234_567,
            geometry: ScreenStreamGeometry(width: 2_796, height: 1_290, contentRotation: turns),
            payload: Data([0x01, 0x64, 0x00, 0x29, 0xAA])
        )

        let encoded = try ScreenStreamBinaryCodec.encode(chunk)
        #expect(encoded[7] == 0x02 | UInt8(turns << 2))
        let decoded = try ScreenStreamBinaryCodec.decode(encoded)
        #expect(decoded == chunk)
        #expect(decoded.geometry.contentRotation == turns)

        // Without the flag the epoch declares nothing.
        let undeclared = try ScreenStreamBinaryCodec.decode(ScreenStreamBinaryCodec.encode(sampleChunk()))
        #expect(undeclared.geometry.contentRotation == nil)
    }

    @Test("TRS1 round-trips HEVC chunks and keeps the codec byte")
    func hevcRoundTrip() throws {
        for kind in [ScreenStreamChunkKind.configuration, .keyframe, .delta] {
            let chunk = try EncodedScreenChunk(
                kind: kind,
                codec: .hevc,
                format: .avcc,
                epoch: ScreenStreamEpoch(rawValue: 3),
                sequence: 7,
                capturedAtMonotonicNanoseconds: 99,
                geometry: ScreenStreamGeometry(width: 1_179, height: 2_556),
                payload: Data([0x01, 0x02, 0x03, 0x04])
            )
            let encoded = try ScreenStreamBinaryCodec.encode(chunk)
            #expect(encoded[5] == 2)
            #expect(try ScreenStreamBinaryCodec.decode(encoded) == chunk)
        }
    }

    @Test("TRS1 v1 rejects HEVC in Annex B framing on encode")
    func rejectsHevcAnnexB() throws {
        let annexB = try EncodedScreenChunk(
            kind: .keyframe,
            codec: .hevc,
            format: .annexB,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: 1,
            capturedAtMonotonicNanoseconds: 1,
            geometry: ScreenStreamGeometry(width: 10, height: 10),
            payload: Data([0x01])
        )
        #expect(throws: TrailClientError.self) {
            _ = try ScreenStreamBinaryCodec.encode(annexB)
        }
    }

    @Test("TRS1 v1 rejects Annex B on encode and wire format 2 on decode")
    func rejectsAnnexB() throws {
        let annexB = try EncodedScreenChunk(
            kind: .delta,
            codec: .h264,
            format: .annexB,
            epoch: ScreenStreamEpoch(rawValue: 9),
            sequence: 42,
            capturedAtMonotonicNanoseconds: 1_234_567,
            geometry: ScreenStreamGeometry(width: 1_290, height: 2_796),
            payload: Data([0x01, 0x64, 0x00, 0x29, 0xAA])
        )

        do {
            _ = try ScreenStreamBinaryCodec.encode(annexB)
            Issue.record("Expected Annex B encoding to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        var wireFormatTwo = try ScreenStreamBinaryCodec.encode(sampleChunk())
        wireFormatTwo[6] = 2
        do {
            _ = try ScreenStreamBinaryCodec.decode(wireFormatTwo)
            Issue.record("Expected TRS1 wire format 2 to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("TRS1 emits a fixed 44-byte big-endian header")
    func fixedBigEndianHeader() throws {
        let chunk = try EncodedScreenChunk(
            kind: .keyframe,
            codec: .h264,
            format: .avcc,
            epoch: ScreenStreamEpoch(rawValue: 0x01_02_03_04_05_06_07_08),
            sequence: 0x11_12_13_14_15_16_17_18,
            capturedAtMonotonicNanoseconds: 0x21_22_23_24_25_26_27_28,
            geometry: ScreenStreamGeometry(width: 0x01_02_03_04, height: 0x05_06_07_08),
            payload: Data([0xAA, 0xBB, 0xCC])
        )

        let encoded = try ScreenStreamBinaryCodec.encode(chunk)

        #expect(Array(encoded[0 ..< 8]) == [0x54, 0x52, 0x53, 0x31, 2, 1, 1, 0])
        #expect(Array(encoded[8 ..< 16]) == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(Array(encoded[16 ..< 24]) == [0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18])
        #expect(Array(encoded[24 ..< 32]) == [0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28])
        #expect(Array(encoded[32 ..< 36]) == [1, 2, 3, 4])
        #expect(Array(encoded[36 ..< 40]) == [5, 6, 7, 8])
        #expect(Array(encoded[40 ..< 44]) == [0, 0, 0, 3])
        #expect(Array(encoded[44...]) == [0xAA, 0xBB, 0xCC])
    }

    @Test("TRS1 rejects malformed envelopes", arguments: StreamWireCorruption.allCases)
    func rejectsMalformedEnvelope(corruption: StreamWireCorruption) throws {
        let valid = try ScreenStreamBinaryCodec.encode(sampleChunk())
        let corrupted = corrupt(valid, using: corruption)

        do {
            _ = try ScreenStreamBinaryCodec.decode(corrupted)
            Issue.record("Expected \(corruption) to be rejected")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Public stream models reject zero identities, invalid geometry, and unbounded payloads")
    func publicModelBounds() throws {
        #expect(throws: TrailClientError.self) {
            _ = try ScreenStreamEpoch(rawValue: 0)
        }
        #expect(throws: TrailClientError.self) {
            _ = try ScreenStreamGeometry(width: 0, height: 1)
        }
        #expect(throws: TrailClientError.self) {
            _ = try EncodedScreenChunk(
                kind: .delta,
                codec: .h264,
                format: .avcc,
                epoch: ScreenStreamEpoch(rawValue: 1),
                sequence: 0,
                capturedAtMonotonicNanoseconds: 0,
                geometry: ScreenStreamGeometry(width: 1, height: 1),
                payload: Data([1])
            )
        }
        #expect(throws: TrailClientError.self) {
            _ = try EncodedScreenChunk(
                kind: .delta,
                codec: .h264,
                format: .avcc,
                epoch: ScreenStreamEpoch(rawValue: 1),
                sequence: 1,
                capturedAtMonotonicNanoseconds: 0,
                geometry: ScreenStreamGeometry(width: 1, height: 1),
                payload: Data()
            )
        }
        #expect(throws: TrailClientError.self) {
            _ = try EncodedScreenChunk(
                kind: .delta,
                codec: .h264,
                format: .avcc,
                epoch: ScreenStreamEpoch(rawValue: 1),
                sequence: 1,
                capturedAtMonotonicNanoseconds: 0,
                geometry: ScreenStreamGeometry(width: 1, height: 1),
                payload: Data(
                    repeating: 0,
                    count: ScreenStreamBinaryLimits.maximumPayloadBytes + 1
                )
            )
        }
        #expect(throws: TrailClientError.self) {
            _ = try ScreenStreamDurationHistogram(
                sampleCount: 0,
                totalNanoseconds: 0,
                maximumNanoseconds: 0,
                cumulativeBucketCounts: Array(repeating: 0, count: 14)
            )
        }
    }
}

enum StreamWireVariant: CaseIterable, Sendable {
    case configurationAVCC
    case keyframeAVCC
    case deltaAVCC

    var kind: ScreenStreamChunkKind {
        switch self {
        case .configurationAVCC: .configuration
        case .keyframeAVCC: .keyframe
        case .deltaAVCC: .delta
        }
    }

    var format: ScreenStreamFormat {
        .avcc
    }
}

enum StreamWireCorruption: CaseIterable, Sendable {
    case shortHeader
    case invalidMagic
    case unknownKind
    case unknownCodec
    case unknownFormat
    case unsupportedFlags
    case undefinedFlagBit
    case turnsWithoutRotationFlag
    case zeroEpoch
    case zeroSequence
    case zeroWidth
    case zeroHeight
    case emptyPayload
    case oversizedPayloadDeclaration
    case truncatedPayload
    case trailingBytes
}

private func sampleChunk(
    variant: StreamWireVariant = .keyframeAVCC
) throws -> EncodedScreenChunk {
    try EncodedScreenChunk(
        kind: variant.kind,
        codec: .h264,
        format: variant.format,
        epoch: ScreenStreamEpoch(rawValue: 9),
        sequence: 42,
        capturedAtMonotonicNanoseconds: 1_234_567,
        geometry: ScreenStreamGeometry(width: 1_290, height: 2_796),
        payload: Data([0x01, 0x64, 0x00, 0x29, 0xAA])
    )
}

private func corrupt(_ valid: Data, using corruption: StreamWireCorruption) -> Data {
    var data = valid
    switch corruption {
    case .shortHeader:
        return Data(data.prefix(ScreenStreamBinaryLimits.headerBytes - 1))
    case .invalidMagic:
        data[0] = 0
    case .unknownKind:
        data[4] = 0xFF
    case .unknownCodec:
        data[5] = 0xFF
    case .unknownFormat:
        data[6] = 0xFF
    case .unsupportedFlags:
        data[7] = 1
    case .undefinedFlagBit:
        data[7] = 0x10
    case .turnsWithoutRotationFlag:
        data[7] = 0x04
    case .zeroEpoch:
        replaceBigEndian(UInt64(0), in: &data, at: 8)
    case .zeroSequence:
        replaceBigEndian(UInt64(0), in: &data, at: 16)
    case .zeroWidth:
        replaceBigEndian(UInt32(0), in: &data, at: 32)
    case .zeroHeight:
        replaceBigEndian(UInt32(0), in: &data, at: 36)
    case .emptyPayload:
        replaceBigEndian(UInt32(0), in: &data, at: 40)
        data = Data(data.prefix(ScreenStreamBinaryLimits.headerBytes))
    case .oversizedPayloadDeclaration:
        replaceBigEndian(
            UInt32(ScreenStreamBinaryLimits.maximumPayloadBytes + 1),
            in: &data,
            at: 40
        )
    case .truncatedPayload:
        data.removeLast()
    case .trailingBytes:
        data.append(0)
    }
    return data
}

private func replaceBigEndian<T: FixedWidthInteger>(
    _ value: T,
    in data: inout Data,
    at offset: Int
) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { bytes in
        data.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
    }
}
