import Foundation

public enum ScreenStreamBinaryLimits {
    public static let headerBytes = 44
    public static let maximumPayloadBytes = 8 * 1_024 * 1_024
    /// The largest valid TRS1 message: the fixed header plus the largest payload.
    public static let maximumMessageBytes = headerBytes + maximumPayloadBytes
}

public enum ScreenStreamCodec: String, Hashable, Sendable {
    case h264
    case hevc
}

public enum ScreenStreamFormat: String, Hashable, Sendable {
    case avcc
    case annexB = "annexb"
}

public enum ScreenStreamChunkKind: String, Hashable, Sendable {
    case configuration
    case keyframe
    case delta
}

public struct ScreenStreamEpoch: Codable, Hashable, Sendable, Comparable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream epoch must be positive."
            )
        }
        self.rawValue = rawValue
    }

    public static func < (lhs: ScreenStreamEpoch, rhs: ScreenStreamEpoch) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(rawValue: container.decode(UInt64.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ScreenStreamGeometry: Hashable, Sendable {
    public let width: Int
    public let height: Int
    /// Clockwise quarter turns the interface is drawn at on the panel for this epoch's frames
    ///; nil when the daemon does not declare it. It travels with the frames, so
    /// a client turns the picture exactly when the frames drawn at the new turn arrive.
    public let contentRotation: Int?

    public init(width: Int, height: Int, contentRotation: Int? = nil) throws {
        guard width > 0,
              height > 0,
              UInt64(width) <= UInt64(UInt32.max),
              UInt64(height) <= UInt64(UInt32.max)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Screen stream dimensions must be positive 32-bit values."
            )
        }
        if let contentRotation, !(0 ... 3).contains(contentRotation) {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Screen stream content rotation must be 0 to 3 quarter turns."
            )
        }
        self.width = width
        self.height = height
        self.contentRotation = contentRotation
    }
}

/// One bounded, encoded frame/configuration unit from the screen stream wire.
public struct EncodedScreenChunk: Hashable, Sendable {
    public let kind: ScreenStreamChunkKind
    public let codec: ScreenStreamCodec
    public let format: ScreenStreamFormat
    public let epoch: ScreenStreamEpoch
    public let sequence: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let geometry: ScreenStreamGeometry
    public let payload: Data

    public init(
        kind: ScreenStreamChunkKind,
        codec: ScreenStreamCodec,
        format: ScreenStreamFormat,
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        geometry: ScreenStreamGeometry,
        payload: Data
    ) throws {
        guard sequence > 0 else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream sequence must be positive."
            )
        }
        guard !payload.isEmpty,
              payload.count <= ScreenStreamBinaryLimits.maximumPayloadBytes
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream payload must be non-empty and bounded.",
                details: [
                    .init(
                        key: "maximumBytes",
                        value: String(ScreenStreamBinaryLimits.maximumPayloadBytes)
                    ),
                ]
            )
        }

        self.kind = kind
        self.codec = codec
        self.format = format
        self.epoch = epoch
        self.sequence = sequence
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.geometry = geometry
        self.payload = payload
    }
}

/// Strict codec for the version-one `TRS1` binary envelope.
///
/// Numeric values are deliberately centralized here: public stream models do not expose wire
/// ordinals, and future protocol versions cannot silently change the v1 mapping.
enum ScreenStreamBinaryCodec {
    private static let magic: UInt32 = 0x54_52_53_31 // "TRS1"
    private static let supportedFlags: UInt8 = 0
    private static let companionFlag: UInt8 = 0x01
    /// Flag 2 declares the epoch's content rotation, in bits 2-3.
    private static let contentRotationFlag: UInt8 = 0x02
    private static let contentRotationShift: UInt8 = 2
    private static let contentRotationMask: UInt8 = 0x0C

    static func encode(_ chunk: EncodedScreenChunk) throws -> Data {
        guard chunk.epoch.rawValue > 0,
              chunk.sequence > 0,
              chunk.format == .avcc,
              chunk.geometry.width > 0,
              chunk.geometry.height > 0,
              UInt64(chunk.geometry.width) <= UInt64(UInt32.max),
              UInt64(chunk.geometry.height) <= UInt64(UInt32.max),
              !chunk.payload.isEmpty,
              chunk.payload.count <= ScreenStreamBinaryLimits.maximumPayloadBytes,
              let payloadLength = UInt32(exactly: chunk.payload.count),
              let width = UInt32(exactly: chunk.geometry.width),
              let height = UInt32(exactly: chunk.geometry.height)
        else {
            throw invalidArgument("The screen stream chunk cannot be represented by TRS1.")
        }

        var encoded = Data()
        encoded.reserveCapacity(ScreenStreamBinaryLimits.headerBytes + chunk.payload.count)
        appendBigEndian(magic, to: &encoded)
        encoded.append(kindByte(chunk.kind))
        encoded.append(codecByte(chunk.codec))
        encoded.append(try formatByte(chunk.format))
        var flags = supportedFlags
        if let contentRotation = chunk.geometry.contentRotation {
            flags |= contentRotationFlag | (UInt8(contentRotation) << contentRotationShift)
        }
        encoded.append(flags)
        appendBigEndian(chunk.epoch.rawValue, to: &encoded)
        appendBigEndian(chunk.sequence, to: &encoded)
        appendBigEndian(chunk.capturedAtMonotonicNanoseconds, to: &encoded)
        appendBigEndian(width, to: &encoded)
        appendBigEndian(height, to: &encoded)
        appendBigEndian(payloadLength, to: &encoded)
        encoded.append(chunk.payload)
        return encoded
    }

    static func decode(_ encoded: Data) throws -> EncodedScreenChunk {
        let decoded = try decodeTagged(encoded)
        guard !decoded.companion else {
            throw protocolMismatch("The TRS1 message uses unsupported flags.")
        }
        return decoded.chunk
    }

    /// Flag 1 marks the companion panel's sequence.
    static func decodeTagged(_ encoded: Data) throws -> (chunk: EncodedScreenChunk, companion: Bool) {
        guard encoded.count >= ScreenStreamBinaryLimits.headerBytes else {
            throw protocolMismatch("The TRS1 message is shorter than its fixed header.")
        }

        let header = encoded.withUnsafeBytes { bytes in
            Header(
                magic: UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self)),
                kind: bytes.load(fromByteOffset: 4, as: UInt8.self),
                codec: bytes.load(fromByteOffset: 5, as: UInt8.self),
                format: bytes.load(fromByteOffset: 6, as: UInt8.self),
                flags: bytes.load(fromByteOffset: 7, as: UInt8.self),
                epoch: UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)),
                sequence: UInt64(
                    bigEndian: bytes.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
                ),
                capturedAtNanoseconds: UInt64(
                    bigEndian: bytes.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
                ),
                width: UInt32(
                    bigEndian: bytes.loadUnaligned(fromByteOffset: 32, as: UInt32.self)
                ),
                height: UInt32(
                    bigEndian: bytes.loadUnaligned(fromByteOffset: 36, as: UInt32.self)
                ),
                payloadLength: UInt32(
                    bigEndian: bytes.loadUnaligned(fromByteOffset: 40, as: UInt32.self)
                )
            )
        }

        guard header.magic == magic else {
            throw protocolMismatch("The screen stream binary magic is not TRS1.")
        }
        let knownFlags = companionFlag | contentRotationFlag | contentRotationMask
        guard header.flags & ~knownFlags == 0,
              header.flags & contentRotationFlag != 0 || header.flags & contentRotationMask == 0
        else {
            throw protocolMismatch("The TRS1 message uses unsupported flags.")
        }
        let contentRotation = header.flags & contentRotationFlag != 0
            ? Int((header.flags & contentRotationMask) >> contentRotationShift)
            : nil
        guard header.epoch > 0 else {
            throw protocolMismatch("The TRS1 epoch must be positive.")
        }
        guard header.sequence > 0 else {
            throw protocolMismatch("The TRS1 sequence must be positive.")
        }
        guard header.width > 0, header.height > 0 else {
            throw protocolMismatch("The TRS1 dimensions must be positive.")
        }
        guard header.payloadLength > 0,
              header.payloadLength <= ScreenStreamBinaryLimits.maximumPayloadBytes
        else {
            throw protocolMismatch("The TRS1 payload length is empty or exceeds its bound.")
        }

        let payloadLength = Int(header.payloadLength)
        let expectedCount = ScreenStreamBinaryLimits.headerBytes + payloadLength
        guard encoded.count == expectedCount else {
            throw protocolMismatch("The TRS1 payload length does not match the message size.")
        }

        let kind = try decodeKind(header.kind)
        let codec = try decodeCodec(header.codec)
        let format = try decodeFormat(header.format)
        let epoch: ScreenStreamEpoch
        let geometry: ScreenStreamGeometry
        do {
            epoch = try ScreenStreamEpoch(rawValue: header.epoch)
            geometry = try ScreenStreamGeometry(
                width: Int(header.width),
                height: Int(header.height),
                contentRotation: contentRotation
            )
        } catch {
            throw protocolMismatch("The TRS1 message contains an invalid epoch or geometry.")
        }

        let payload = Data(encoded[ScreenStreamBinaryLimits.headerBytes ..< expectedCount])
        do {
            return (try EncodedScreenChunk(
                kind: kind,
                codec: codec,
                format: format,
                epoch: epoch,
                sequence: header.sequence,
                capturedAtMonotonicNanoseconds: header.capturedAtNanoseconds,
                geometry: geometry,
                payload: payload
            ), header.flags & companionFlag != 0)
        } catch {
            throw protocolMismatch("The TRS1 message cannot be represented as a stream chunk.")
        }
    }
}

private extension ScreenStreamBinaryCodec {
    struct Header {
        let magic: UInt32
        let kind: UInt8
        let codec: UInt8
        let format: UInt8
        let flags: UInt8
        let epoch: UInt64
        let sequence: UInt64
        let capturedAtNanoseconds: UInt64
        let width: UInt32
        let height: UInt32
        let payloadLength: UInt32
    }

    static func kindByte(_ kind: ScreenStreamChunkKind) -> UInt8 {
        switch kind {
        case .configuration: 1
        case .keyframe: 2
        case .delta: 3
        }
    }

    static func codecByte(_ codec: ScreenStreamCodec) -> UInt8 {
        switch codec {
        case .h264: 1
        case .hevc: 2
        }
    }

    static func formatByte(_ format: ScreenStreamFormat) throws -> UInt8 {
        switch format {
        case .avcc: 1
        case .annexB:
            throw invalidArgument("TRS1 v1 only supports length-prefixed (AVCC) framing.")
        }
    }

    static func decodeKind(_ byte: UInt8) throws -> ScreenStreamChunkKind {
        switch byte {
        case 1: .configuration
        case 2: .keyframe
        case 3: .delta
        default: throw protocolMismatch("The TRS1 chunk kind is unknown.")
        }
    }

    static func decodeCodec(_ byte: UInt8) throws -> ScreenStreamCodec {
        switch byte {
        case 1: .h264
        case 2: .hevc
        default: throw protocolMismatch("The TRS1 codec is unknown.")
        }
    }

    static func decodeFormat(_ byte: UInt8) throws -> ScreenStreamFormat {
        guard byte == 1 else {
            throw protocolMismatch("TRS1 v1 only supports H.264 in AVCC format.")
        }
        return .avcc
    }

    static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    static func protocolMismatch(_ message: String) -> TrailClientError {
        TrailClientError(code: .protocolMismatch, message: message)
    }

    static func invalidArgument(_ message: String) -> TrailClientError {
        TrailClientError(code: .invalidArgument, message: message)
    }
}
