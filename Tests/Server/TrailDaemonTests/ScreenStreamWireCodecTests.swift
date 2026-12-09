import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Screen stream binary wire codec")
struct ScreenStreamWireCodecTests {
    @Test("encodes the stable 44-byte big-endian v1 header")
    func stableHeader() throws {
        let chunk = try Self.chunk(
            kind: .keyframe,
            format: .avcc,
            epoch: 0x0102_0304_0506_0708,
            sequence: 0x1112_1314_1516_1718,
            capturedAt: 0x2122_2324_2526_2728,
            width: 320,
            height: 640,
            payload: Data([0xAA, 0xBB, 0xCC])
        )

        let encoded = try ScreenStreamWireCodec.encode(chunk)

        #expect(encoded == Data([
            0x54, 0x52, 0x53, 0x31,
            0x02, 0x01, 0x01, 0x00,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18,
            0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28,
            0x00, 0x00, 0x01, 0x40,
            0x00, 0x00, 0x02, 0x80,
            0x00, 0x00, 0x00, 0x03,
            0xAA, 0xBB, 0xCC,
        ]))
    }

    @Test(
        "round-trips every stable kind and format mapping",
        arguments: [ScreenStreamChunkKind.configuration, .keyframe, .delta],
        [ScreenStreamFormat.avcc, .annexB]
    )
    func stableMappings(kind: ScreenStreamChunkKind, format: ScreenStreamFormat) throws {
        let source = try Self.chunk(kind: kind, format: format)

        let decoded = try ScreenStreamWireCodec.decode(ScreenStreamWireCodec.encode(source))

        #expect(decoded.kind == kind)
        #expect(decoded.codec == .h264)
        #expect(decoded.format == format)
        #expect(decoded.epoch == source.epoch)
        #expect(decoded.sequence == source.sequence)
        #expect(decoded.capturedAtMonotonicNanoseconds == source.capturedAtMonotonicNanoseconds)
        #expect(decoded.geometry.pixelSize == source.geometry.pixelSize)
        #expect(decoded.payload == source.payload)
    }

    @Test("rejects a frame shorter than the fixed header")
    func truncatedHeader() {
        #expect(throws: ScreenStreamWireCodecError.headerTooShort(actualBytes: 43)) {
            try ScreenStreamWireCodec.decode(Data(repeating: 0, count: 43))
        }
    }

    @Test("rejects invalid magic and unsupported flags")
    func magicAndFlags() throws {
        let valid = try ScreenStreamWireCodec.encode(Self.chunk())

        var badMagic = valid
        badMagic[0] = 0
        #expect(throws: ScreenStreamWireCodecError.invalidMagic) {
            try ScreenStreamWireCodec.decode(badMagic)
        }

        // 0x01 companion panel, 0x02 + bits 2-3 content rotation; 0x10 is undefined.
        var badFlags = valid
        badFlags[7] = 0x10
        #expect(throws: ScreenStreamWireCodecError.unsupportedFlags(0x10)) {
            try ScreenStreamWireCodec.decode(badFlags)
        }
        // Rotation bits without the rotation flag are not a declaration.
        var strayTurns = valid
        strayTurns[7] = 0x04
        #expect(throws: ScreenStreamWireCodecError.unsupportedFlags(0x04)) {
            try ScreenStreamWireCodec.decode(strayTurns)
        }
    }

    @Test("declares the epoch's content rotation only when asked and the geometry has a display")
    func contentRotationFlag() throws {
        for turns in 0 ... 3 {
            let chunk = try Self.chunk(contentRotation: turns)
            let declared = try ScreenStreamWireCodec.encodeSegments(
                chunk, declaresContentRotation: true
            ).materialized()
            #expect(declared[7] == 0x02 | UInt8(turns << 2))
            #expect(try ScreenStreamWireCodec.decodeTagged(declared).contentRotation == turns)

            // Not asked: nothing is declared.
            let undeclared = try ScreenStreamWireCodec.encode(chunk)
            #expect(undeclared[7] == 0x00)
            #expect(try ScreenStreamWireCodec.decodeTagged(undeclared).contentRotation == nil)
        }
        // A geometry without a display (a panel mid-switch) declares nothing.
        let bare = try ScreenStreamWireCodec.encodeSegments(
            Self.chunk(), declaresContentRotation: true
        ).materialized()
        #expect(bare[7] == 0x00)

        let companion = try ScreenStreamWireCodec.encodeSegments(
            Self.chunk(contentRotation: 3), companion: true, declaresContentRotation: true
        ).materialized()
        let decoded = try ScreenStreamWireCodec.decodeTagged(companion)
        #expect(decoded.companion)
        #expect(decoded.contentRotation == 3)
    }

    @Test(
        "rejects unknown and reserved enum codes",
        arguments: [
            InvalidEnum(offset: 4, value: 0, expected: .unknownChunkKind(0)),
            InvalidEnum(offset: 4, value: 0xFF, expected: .unknownChunkKind(0xFF)),
            InvalidEnum(offset: 5, value: 0, expected: .unknownCodec(0)),
            InvalidEnum(offset: 5, value: 0xFF, expected: .unknownCodec(0xFF)),
            InvalidEnum(offset: 6, value: 0, expected: .unknownFormat(0)),
            InvalidEnum(offset: 6, value: 0xFF, expected: .unknownFormat(0xFF)),
        ]
    )
    func unknownEnums(_ invalid: InvalidEnum) throws {
        var frame = try ScreenStreamWireCodec.encode(Self.chunk())
        frame[invalid.offset] = invalid.value

        #expect(throws: invalid.expected) {
            try ScreenStreamWireCodec.decode(frame)
        }
    }

    @Test("rejects zero epoch and sequence before domain construction")
    func identityBounds() throws {
        let valid = try ScreenStreamWireCodec.encode(Self.chunk())

        var zeroEpoch = valid
        zeroEpoch.replaceSubrange(8..<16, with: repeatElement(0, count: 8))
        #expect(throws: ScreenStreamWireCodecError.invalidEpoch) {
            try ScreenStreamWireCodec.decode(zeroEpoch)
        }

        var zeroSequence = valid
        zeroSequence.replaceSubrange(16..<24, with: repeatElement(0, count: 8))
        #expect(throws: ScreenStreamWireCodecError.invalidSequence) {
            try ScreenStreamWireCodec.decode(zeroSequence)
        }
    }

    @Test("rejects zero width and height before domain construction")
    func geometryBounds() throws {
        let valid = try ScreenStreamWireCodec.encode(Self.chunk(width: 320, height: 640))

        var zeroWidth = valid
        zeroWidth.replaceSubrange(32..<36, with: repeatElement(0, count: 4))
        #expect(throws: ScreenStreamWireCodecError.invalidGeometry(width: 0, height: 640)) {
            try ScreenStreamWireCodec.decode(zeroWidth)
        }

        var zeroHeight = valid
        zeroHeight.replaceSubrange(36..<40, with: repeatElement(0, count: 4))
        #expect(throws: ScreenStreamWireCodecError.invalidGeometry(width: 320, height: 0)) {
            try ScreenStreamWireCodec.decode(zeroHeight)
        }
    }

    @Test("rejects empty, oversized, truncated, and trailing payloads")
    func payloadBoundsAndExactLength() throws {
        let valid = try ScreenStreamWireCodec.encode(Self.chunk(payload: Data([1, 2, 3])))

        var empty = valid.prefix(ScreenStreamWireCodec.headerLength)
        empty.replaceSubrange(40..<44, with: repeatElement(0, count: 4))
        #expect(throws: ScreenStreamWireCodecError.emptyPayload) {
            try ScreenStreamWireCodec.decode(Data(empty))
        }

        var oversized = Data(valid.prefix(ScreenStreamWireCodec.headerLength))
        let tooLarge = UInt32(ScreenStreamLimits.maximumPayloadBytes + 1)
        oversized.replaceSubrange(40..<44, with: Self.bigEndianBytes(tooLarge))
        #expect(throws: ScreenStreamWireCodecError.payloadTooLarge(
            declaredBytes: Int(tooLarge),
            maximumBytes: ScreenStreamLimits.maximumPayloadBytes
        )) {
            try ScreenStreamWireCodec.decode(oversized)
        }

        #expect(throws: ScreenStreamWireCodecError.lengthMismatch(
            declaredPayloadBytes: 3,
            actualFrameBytes: valid.count - 1
        )) {
            try ScreenStreamWireCodec.decode(valid.dropLast())
        }

        var trailing = valid
        trailing.append(4)
        #expect(throws: ScreenStreamWireCodecError.lengthMismatch(
            declaredPayloadBytes: 3,
            actualFrameBytes: trailing.count
        )) {
            try ScreenStreamWireCodec.decode(trailing)
        }
    }

    @Test("derives missing pixel dimensions and rejects values outside UInt32")
    func encodeGeometryBounds() throws {
        let derivedGeometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 160, height: 320),
            scale: 2
        )
        let derived = try EncodedScreenChunk(
            kind: .delta,
            codec: .h264,
            format: .avcc,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: 1,
            capturedAtMonotonicNanoseconds: 1,
            geometry: derivedGeometry,
            payload: Data([1])
        )
        let decoded = try ScreenStreamWireCodec.decode(ScreenStreamWireCodec.encode(derived))
        #expect(decoded.geometry.pixelSize == (try ScreenPixelSize(width: 320, height: 640)))

        let hugeWidth = Double(UInt32.max) + 1
        let oversizedGeometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: hugeWidth, height: 1),
            scale: 1
        )
        let oversized = try EncodedScreenChunk(
            kind: .delta,
            codec: .h264,
            format: .avcc,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: 1,
            capturedAtMonotonicNanoseconds: 1,
            geometry: oversizedGeometry,
            payload: Data([1])
        )
        #expect(throws: ScreenStreamWireCodecError.geometryOutOfRange(
            width: hugeWidth,
            height: 1
        )) {
            try ScreenStreamWireCodec.encode(oversized)
        }
    }

    struct InvalidEnum: Sendable, CustomTestStringConvertible {
        let offset: Int
        let value: UInt8
        let expected: ScreenStreamWireCodecError

        var testDescription: String { "offset=\(offset), value=\(value)" }
    }

    private static func chunk(
        kind: ScreenStreamChunkKind = .delta,
        format: ScreenStreamFormat = .avcc,
        epoch: UInt64 = 7,
        sequence: UInt64 = 11,
        capturedAt: UInt64 = 13,
        width: Int = 320,
        height: Int = 640,
        payload: Data = Data([1, 2, 3]),
        contentRotation: Int? = nil
    ) throws -> EncodedScreenChunk {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width) / 2,
                height: Double(height) / 2
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 2,
            display: try contentRotation.map { turns in
                try ScreenDisplay(
                    identifier: 0,
                    panelCount: 1,
                    posture: nil,
                    nativePixelSize: turns % 2 == 1
                        ? ScreenPixelSize(width: height, height: width)
                        : ScreenPixelSize(width: width, height: height),
                    contentRotation: turns
                )
            }
        )
        return try EncodedScreenChunk(
            kind: kind,
            codec: .h264,
            format: format,
            epoch: ScreenStreamEpoch(rawValue: epoch),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: capturedAt,
            geometry: geometry,
            payload: payload
        )
    }

    private static func bigEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        stride(from: (MemoryLayout<T>.size - 1) * 8, through: 0, by: -8).map {
            UInt8(truncatingIfNeeded: value >> T($0))
        }
    }
}
