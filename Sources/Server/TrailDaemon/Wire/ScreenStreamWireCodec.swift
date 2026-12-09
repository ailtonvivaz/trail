import Foundation
import TrailRuntime

enum ScreenStreamWireCodecError: Error, Sendable, Equatable {
    case headerTooShort(actualBytes: Int)
    case invalidMagic
    case unknownChunkKind(UInt8)
    case unknownCodec(UInt8)
    case unknownFormat(UInt8)
    case unsupportedFlags(UInt8)
    case invalidEpoch
    case invalidSequence
    case invalidGeometry(width: UInt32, height: UInt32)
    case emptyPayload
    case payloadTooLarge(declaredBytes: Int, maximumBytes: Int)
    case lengthMismatch(declaredPayloadBytes: Int, actualFrameBytes: Int)
    case geometryOutOfRange(width: Double, height: Double)
}

/// COW payload plus its small fixed header. The transport can copy both directly into its
/// network buffer without first materializing a second full-size `Data` envelope.
struct ScreenStreamWireSegments: Sendable, Hashable {
    let header: Data
    let payload: Data

    var byteCount: Int { header.count + payload.count }

    func materialized() -> Data {
        var frame = Data(capacity: byteCount)
        frame.append(header)
        frame.append(payload)
        return frame
    }
}

enum ScreenStreamWireCodec {
    static let headerLength = 44

    private static let magic: [UInt8] = [0x54, 0x52, 0x53, 0x31] // TRS1
    private static let noFlags: UInt8 = 0
    /// The chunk belongs to the companion panel's sequence (`ScreenStreamEvent.companion`), not
    /// the lit panel's.
    static let companionFlag: UInt8 = 0x01
    /// The chunk's epoch declares the interface's turn on the panel (flag 2, the
    /// clockwise quarter turns in bits 2-3), so a client turns the picture with the frames that
    /// carry it instead of a geometry read that arrives before or after them.
    static let contentRotationFlag: UInt8 = 0x02
    static let contentRotationShift: UInt8 = 2
    static let contentRotationMask: UInt8 = 0x0C

    static func encode(_ chunk: EncodedScreenChunk) throws -> Data {
        try encodeSegments(chunk).materialized()
    }

    static func encodeSegments(
        _ chunk: EncodedScreenChunk,
        companion: Bool = false,
        declaresContentRotation: Bool = false
    ) throws -> ScreenStreamWireSegments {
        let pixelDimensions = try pixelDimensions(for: chunk.geometry)

        var header = Data(capacity: headerLength)
        header.append(contentsOf: magic)
        header.append(kindCode(chunk.kind))
        header.append(codecCode(chunk.codec))
        header.append(formatCode(chunk.format))
        var flags = companion ? companionFlag : noFlags
        if declaresContentRotation, let display = chunk.geometry.display {
            flags |= contentRotationFlag
                | (UInt8(display.contentRotation & 0x03) << contentRotationShift)
        }
        header.append(flags)
        header.appendBigEndian(chunk.epoch.rawValue)
        header.appendBigEndian(chunk.sequence)
        header.appendBigEndian(chunk.capturedAtMonotonicNanoseconds)
        header.appendBigEndian(pixelDimensions.width)
        header.appendBigEndian(pixelDimensions.height)
        header.appendBigEndian(UInt32(chunk.payload.count))
        precondition(header.count == headerLength)
        return ScreenStreamWireSegments(header: header, payload: chunk.payload)
    }

    static func decode(_ frame: Data) throws -> EncodedScreenChunk {
        try decodeTagged(frame).chunk
    }

    static func decodeTagged(
        _ frame: Data
    ) throws -> (chunk: EncodedScreenChunk, companion: Bool, contentRotation: Int?) {
        guard frame.count >= headerLength else {
            throw ScreenStreamWireCodecError.headerTooShort(actualBytes: frame.count)
        }

        guard bytes(in: frame, range: 0..<4) == magic else {
            throw ScreenStreamWireCodecError.invalidMagic
        }

        let kind = try chunkKind(for: byte(in: frame, at: 4))
        let codec = try codec(for: byte(in: frame, at: 5))
        let format = try format(for: byte(in: frame, at: 6))
        let flags = byte(in: frame, at: 7)
        let knownFlags = companionFlag | contentRotationFlag | contentRotationMask
        guard flags & ~knownFlags == 0,
              flags & contentRotationFlag != 0 || flags & contentRotationMask == 0
        else {
            throw ScreenStreamWireCodecError.unsupportedFlags(flags)
        }
        let contentRotation = flags & contentRotationFlag != 0
            ? Int((flags & contentRotationMask) >> contentRotationShift)
            : nil

        let epochValue: UInt64 = readBigEndian(frame, at: 8)
        guard epochValue > 0 else {
            throw ScreenStreamWireCodecError.invalidEpoch
        }

        let sequence: UInt64 = readBigEndian(frame, at: 16)
        guard sequence > 0 else {
            throw ScreenStreamWireCodecError.invalidSequence
        }

        let capturedAt: UInt64 = readBigEndian(frame, at: 24)
        let width: UInt32 = readBigEndian(frame, at: 32)
        let height: UInt32 = readBigEndian(frame, at: 36)
        guard width > 0, height > 0 else {
            throw ScreenStreamWireCodecError.invalidGeometry(width: width, height: height)
        }

        let declaredPayloadLength = Int(readBigEndian(frame, at: 40) as UInt32)
        guard declaredPayloadLength > 0 else {
            throw ScreenStreamWireCodecError.emptyPayload
        }
        guard declaredPayloadLength <= ScreenStreamLimits.maximumPayloadBytes else {
            throw ScreenStreamWireCodecError.payloadTooLarge(
                declaredBytes: declaredPayloadLength,
                maximumBytes: ScreenStreamLimits.maximumPayloadBytes
            )
        }

        let expectedFrameLength = headerLength + declaredPayloadLength
        guard frame.count == expectedFrameLength else {
            throw ScreenStreamWireCodecError.lengthMismatch(
                declaredPayloadBytes: declaredPayloadLength,
                actualFrameBytes: frame.count
            )
        }

        let pixelSize = try ScreenPixelSize(width: Int(width), height: Int(height))
        let viewport = try ScreenRect(
            x: 0,
            y: 0,
            width: Double(width),
            height: Double(height)
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: viewport,
            pixelSize: pixelSize,
            scale: 1
        )
        let payload = frame.subdata(in: headerLength..<expectedFrameLength)

        let chunk = try EncodedScreenChunk(
            kind: kind,
            codec: codec,
            format: format,
            epoch: ScreenStreamEpoch(rawValue: epochValue),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: capturedAt,
            geometry: geometry,
            payload: payload
        )
        return (chunk, flags & companionFlag != 0, contentRotation)
    }

    private static func kindCode(_ kind: ScreenStreamChunkKind) -> UInt8 {
        switch kind {
        case .configuration: 0x01
        case .keyframe: 0x02
        case .delta: 0x03
        }
    }

    private static func chunkKind(for code: UInt8) throws -> ScreenStreamChunkKind {
        switch code {
        case 0x01: .configuration
        case 0x02: .keyframe
        case 0x03: .delta
        default: throw ScreenStreamWireCodecError.unknownChunkKind(code)
        }
    }

    private static func codecCode(_ codec: ScreenStreamCodec) -> UInt8 {
        switch codec {
        case .h264: 0x01
        case .hevc: 0x02
        }
    }

    private static func codec(for code: UInt8) throws -> ScreenStreamCodec {
        switch code {
        case 0x01: .h264
        case 0x02: .hevc
        default: throw ScreenStreamWireCodecError.unknownCodec(code)
        }
    }

    private static func formatCode(_ format: ScreenStreamFormat) -> UInt8 {
        switch format {
        case .avcc: 0x01
        case .annexB: 0x02
        }
    }

    private static func format(for code: UInt8) throws -> ScreenStreamFormat {
        switch code {
        case 0x01: .avcc
        case 0x02: .annexB
        default: throw ScreenStreamWireCodecError.unknownFormat(code)
        }
    }

    private static func pixelDimensions(
        for geometry: ScreenGeometry
    ) throws -> (width: UInt32, height: UInt32) {
        let width: Double
        let height: Double
        if let pixelSize = geometry.pixelSize {
            width = Double(pixelSize.width)
            height = Double(pixelSize.height)
        } else {
            width = (geometry.viewportInScreenPoints.width * geometry.scale).rounded()
            height = (geometry.viewportInScreenPoints.height * geometry.scale).rounded()
        }

        guard width.isFinite,
              height.isFinite,
              width >= 1,
              height >= 1,
              width <= Double(UInt32.max),
              height <= Double(UInt32.max)
        else {
            throw ScreenStreamWireCodecError.geometryOutOfRange(width: width, height: height)
        }
        return (UInt32(width), UInt32(height))
    }

    private static func byte(in data: Data, at offset: Int) -> UInt8 {
        data[data.index(data.startIndex, offsetBy: offset)]
    }

    private static func bytes(in data: Data, range: Range<Int>) -> [UInt8] {
        range.map { byte(in: data, at: $0) }
    }

    private static func readBigEndian<T: FixedWidthInteger>(_ data: Data, at offset: Int) -> T {
        var value: T = 0
        for byteOffset in 0..<MemoryLayout<T>.size {
            value = (value << 8) | T(byte(in: data, at: offset + byteOffset))
        }
        return value
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        for shift in stride(from: (MemoryLayout<T>.size - 1) * 8, through: 0, by: -8) {
            append(UInt8(truncatingIfNeeded: value >> T(shift)))
        }
    }
}
