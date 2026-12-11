import Foundation
import TrailLogging
import TrailRuntime

/// The H.264 encoder contract every Trail screen stream encodes through, whatever the host: session
/// configuration, exactly-once completion of every accepted frame, and AVCC payloads with the `avcC`
/// record a WebCodecs decoder takes. VideoToolbox encodes on the Mac (`H264VideoToolboxEncoding`),
/// libavcodec loaded at run time on Linux (`H264LibavcodecEncoding`). `H264EncoderFrame` and
/// `H264PresentationTime` are each host's own types (`CVPixelBuffer`/`CMTime` on the Mac).

enum H264EncodingLog {
    static let runtime = TrailLogger(.media, "h264-encoding")
}

package struct H264EncoderConfiguration: Sendable, Hashable {
    package let targetFrameRate: Int
    package let averageBitRate: Int
    package let maximumKeyFrameInterval: Int

    package init(
        targetFrameRate: Int = 60,
        averageBitRate: Int = 6_000_000,
        maximumKeyFrameInterval: Int = 600
    ) {
        precondition(targetFrameRate > 0 && targetFrameRate <= Int(Int32.max))
        precondition(averageBitRate > 0)
        precondition(maximumKeyFrameInterval > 0)
        self.targetFrameRate = targetFrameRate
        self.averageBitRate = averageBitRate
        self.maximumKeyFrameInterval = maximumKeyFrameInterval
    }

}

package struct H264CompressionOutput: Sendable, Hashable {
    package let isKeyframe: Bool
    package let decoderConfiguration: Data?
    package let payload: Data

    package init(isKeyframe: Bool, decoderConfiguration: Data?, payload: Data) {
        self.isKeyframe = isKeyframe
        self.decoderConfiguration = decoderConfiguration
        self.payload = payload
    }
}

package enum H264CompressionOutcome: Sendable, Hashable {
    case encoded(H264CompressionOutput)
    case dropped
}

package protocol H264CompressionSession: Sendable {
    /// The implementation must invoke completion exactly once on its configured media queue.
    func encode(
        pixelBuffer: H264EncoderFrame,
        presentationTime: H264PresentationTime,
        epochRawValue: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<H264CompressionOutcome, TrailError>
        ) -> Void
    )

    func invalidate()
}

package protocol H264CompressionSessionFactory: Sendable {
    func makeSession(
        width: Int,
        height: Int,
        configuration: H264EncoderConfiguration,
        mediaQueue: DispatchQueue,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any H264CompressionSession
}

package enum H264AVCCAccessUnit {
    package static func containsIDR(_ payload: Data, nalUnitHeaderLength: Int) -> Bool {
        guard !payload.isEmpty,
              (1 ... 4).contains(nalUnitHeaderLength),
              nalUnitHeaderLength != 3
        else { return false }

        return payload.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            var offset = 0
            while offset <= bytes.count - nalUnitHeaderLength {
                var nalUnitLength = 0
                for index in 0 ..< nalUnitHeaderLength {
                    let (shifted, overflow) = nalUnitLength.multipliedReportingOverflow(by: 256)
                    guard !overflow else { return false }
                    let (nextLength, additionOverflow) = shifted.addingReportingOverflow(
                        Int(baseAddress[offset + index])
                    )
                    guard !additionOverflow else { return false }
                    nalUnitLength = nextLength
                }
                offset += nalUnitHeaderLength
                guard nalUnitLength > 0, nalUnitLength <= bytes.count - offset else {
                    return false
                }
                if baseAddress[offset] & 0x1F == 5 { return true }
                offset += nalUnitLength
            }
            return false
        }
    }
}

package enum H264AVCCBuilder {
    static let maximumDecoderConfigurationBytes = 1_048_576

    package static func decoderConfiguration(
        parameterSets: [Data],
        nalUnitHeaderLength: Int
    ) throws -> Data {
        let sequenceParameterSets = parameterSets.filter { ($0.first.map { $0 & 0x1F }) == 7 }
        let pictureParameterSets = parameterSets.filter { ($0.first.map { $0 & 0x1F }) == 8 }
        guard let firstSPS = sequenceParameterSets.first,
              firstSPS.count >= 4,
              !pictureParameterSets.isEmpty,
              sequenceParameterSets.count <= 31,
              pictureParameterSets.count <= 255,
              (1 ... 4).contains(nalUnitHeaderLength),
              nalUnitHeaderLength != 3,
              parameterSets.allSatisfy({ $0.count <= Int(UInt16.max) })
        else {
            throw invalidConfiguration(
                "The H.264 parameter sets cannot form a bounded avcC record."
            )
        }
        guard !profileUsesExtendedSyntax(firstSPS[1]) else {
            throw invalidConfiguration(
                "A High-profile H.264 stream requires the complete avcC atom from its format description."
            )
        }

        let resultSize = sequenceParameterSets.reduce(7) { $0 + 2 + $1.count }
            + pictureParameterSets.reduce(1) { $0 + 2 + $1.count }
        guard resultSize <= maximumDecoderConfigurationBytes else {
            throw invalidConfiguration(
                "The H.264 parameter sets exceed the bounded avcC configuration size."
            )
        }

        var result = Data()
        result.reserveCapacity(resultSize)
        result.append(1)
        result.append(firstSPS[1])
        result.append(firstSPS[2])
        result.append(firstSPS[3])
        result.append(0xFC | UInt8(nalUnitHeaderLength - 1))
        result.append(0xE0 | UInt8(sequenceParameterSets.count))
        for parameterSet in sequenceParameterSets {
            appendLengthAndBytes(parameterSet, to: &result)
        }
        result.append(UInt8(pictureParameterSets.count))
        for parameterSet in pictureParameterSets {
            appendLengthAndBytes(parameterSet, to: &result)
        }
        try validateDecoderConfiguration(result)
        return result
    }

    static func validateDecoderConfiguration(_ data: Data) throws {
        guard data.count >= 7, data.count <= maximumDecoderConfigurationBytes else {
            throw invalidConfiguration(
                "The H.264 avcC atom is empty, truncated, or oversized.",
                byteCount: data.count
            )
        }

        var cursor = DecoderConfigurationCursor(bytes: Array(data))
        guard try cursor.readByte() == 1 else {
            throw invalidConfiguration("The H.264 avcC atom has an unsupported version.")
        }
        let profile = try cursor.readByte()
        let profileCompatibility = try cursor.readByte()
        let level = try cursor.readByte()

        let lengthSizeField = try cursor.readByte()
        guard lengthSizeField & 0xFC == 0xFC else {
            throw invalidConfiguration("The H.264 avcC NAL-length field has invalid reserved bits.")
        }
        let nalUnitHeaderLength = Int(lengthSizeField & 0x03) + 1
        guard nalUnitHeaderLength != 3 else {
            throw invalidConfiguration("The H.264 avcC atom declares a three-byte NAL length.")
        }

        let sequenceParameterSetCountField = try cursor.readByte()
        guard sequenceParameterSetCountField & 0xE0 == 0xE0 else {
            throw invalidConfiguration("The H.264 avcC SPS-count field has invalid reserved bits.")
        }
        let sequenceParameterSetCount = Int(sequenceParameterSetCountField & 0x1F)
        guard sequenceParameterSetCount > 0 else {
            throw invalidConfiguration("The H.264 avcC atom does not contain an SPS.")
        }

        var firstSequenceParameterSet: [UInt8]?
        for index in 0 ..< sequenceParameterSetCount {
            let parameterSet = try cursor.readNALUnit(expectedType: 7)
            if index == 0 {
                firstSequenceParameterSet = Array(parameterSet)
            }
        }

        let pictureParameterSetCount = Int(try cursor.readByte())
        guard pictureParameterSetCount > 0 else {
            throw invalidConfiguration("The H.264 avcC atom does not contain a PPS.")
        }
        for _ in 0 ..< pictureParameterSetCount {
            _ = try cursor.readNALUnit(expectedType: 8)
        }

        guard let firstSequenceParameterSet,
              firstSequenceParameterSet.count >= 4,
              firstSequenceParameterSet[1] == profile,
              firstSequenceParameterSet[2] == profileCompatibility,
              firstSequenceParameterSet[3] == level
        else {
            throw invalidConfiguration(
                "The H.264 avcC profile fields do not match its first SPS."
            )
        }

        if profileUsesExtendedSyntax(profile) {
            let chromaFormatField = try cursor.readByte()
            let bitDepthLumaField = try cursor.readByte()
            let bitDepthChromaField = try cursor.readByte()
            guard chromaFormatField & 0xFC == 0xFC,
                  bitDepthLumaField & 0xF8 == 0xF8,
                  bitDepthChromaField & 0xF8 == 0xF8
            else {
                throw invalidConfiguration(
                    "The High-profile H.264 avcC extension has invalid reserved bits."
                )
            }

            let sequenceParameterSetExtensionCount = Int(try cursor.readByte())
            for _ in 0 ..< sequenceParameterSetExtensionCount {
                _ = try cursor.readNALUnit(expectedType: 13)
            }
        }

        guard cursor.isAtEnd else {
            throw invalidConfiguration("The H.264 avcC atom contains unparsed trailing bytes.")
        }
    }

    private static func profileUsesExtendedSyntax(_ profile: UInt8) -> Bool {
        switch profile {
        case 44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 144, 244:
            true
        default:
            false
        }
    }

    static func invalidConfiguration(
        _ message: String,
        byteCount: Int? = nil
    ) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: message,
            details: byteCount.map { [.init(key: "bytes", value: String($0))] } ?? []
        )
    }

    private static func appendLengthAndBytes(_ data: Data, to destination: inout Data) {
        let length = UInt16(data.count)
        destination.append(UInt8(length >> 8))
        destination.append(UInt8(length & 0xFF))
        destination.append(data)
    }

    private struct DecoderConfigurationCursor {
        let bytes: [UInt8]
        var offset = 0

        var isAtEnd: Bool {
            offset == bytes.count
        }

        mutating func readByte() throws -> UInt8 {
            guard offset < bytes.count else {
                throw H264AVCCBuilder.invalidConfiguration(
                    "The H.264 avcC atom ended before all fields were present."
                )
            }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func readNALUnit(expectedType: UInt8) throws -> ArraySlice<UInt8> {
            let highByte = UInt16(try readByte())
            let lowByte = UInt16(try readByte())
            let length = Int((highByte << 8) | lowByte)
            guard length > 0,
                  length <= bytes.count - offset
            else {
                throw H264AVCCBuilder.invalidConfiguration(
                    "The H.264 avcC atom contains a truncated parameter set."
                )
            }

            let end = offset + length
            let parameterSet = bytes[offset ..< end]
            offset = end
            guard let header = parameterSet.first,
                  header & 0x1F == expectedType
            else {
                throw H264AVCCBuilder.invalidConfiguration(
                    "The H.264 avcC atom contains an unexpected parameter-set NAL type."
                )
            }
            return parameterSet
        }
    }
}
