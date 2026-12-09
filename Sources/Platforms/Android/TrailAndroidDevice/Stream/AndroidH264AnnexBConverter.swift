import Foundation
import TrailRuntime

/// Converts the bounded H.264 Annex-B payloads emitted by scrcpy into the AVCC representation
/// consumed by Trail's screen-stream transport. This is framing conversion only; NAL bytes are
/// never decoded or re-encoded.
struct AndroidH264AnnexBConverter: Sendable {
    private struct NALUnit {
        let range: Range<Int>
        let type: UInt8
    }

    private struct HighProfileFields {
        let chromaFormat: UInt8
        let bitDepthLumaMinusEight: UInt8
        let bitDepthChromaMinusEight: UInt8
    }

    private let maximumOutputBytes: Int

    init(maximumOutputBytes: Int = ScreenStreamLimits.maximumPayloadBytes) {
        precondition(maximumOutputBytes > 0)
        self.maximumOutputBytes = maximumOutputBytes
    }

    func convert(kind: ScreenStreamChunkKind, payload: Data) throws -> Data {
        let units = try parseNALUnits(payload)
        switch kind {
        case .configuration:
            return try makeDecoderConfiguration(units: units, payload: payload)
        case .keyframe, .delta:
            return try makeAccessUnit(units: units, payload: payload)
        }
    }

    private func parseNALUnits(_ payload: Data) throws -> [NALUnit] {
        guard !payload.isEmpty else { throw AndroidH264AnnexBConversionError.emptyPayload }
        guard payload.count <= maximumOutputBytes else {
            throw AndroidH264AnnexBConversionError.outputTooLarge(
                attempted: payload.count,
                limit: maximumOutputBytes
            )
        }

        return try payload.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            guard let firstStartCodeLength = startCodeLength(in: bytes, at: 0) else {
                throw AndroidH264AnnexBConversionError.missingStartCode
            }

            var units: [NALUnit] = []
            var unitStart = firstStartCodeLength
            while true {
                var nextStartCode: (offset: Int, length: Int)?
                var cursor = unitStart
                while cursor < bytes.count {
                    if let length = startCodeLength(in: bytes, at: cursor) {
                        nextStartCode = (cursor, length)
                        break
                    }
                    cursor += 1
                }

                var unitEnd = nextStartCode?.offset ?? bytes.count
                while unitEnd > unitStart, bytes[unitEnd - 1] == 0 {
                    unitEnd -= 1
                }
                guard unitEnd > unitStart else {
                    throw AndroidH264AnnexBConversionError.emptyNALUnit
                }
                let header = bytes[unitStart]
                guard header & 0x80 == 0 else {
                    throw AndroidH264AnnexBConversionError.invalidNALHeader(header)
                }
                let type = header & 0x1F
                guard type != 0 else {
                    throw AndroidH264AnnexBConversionError.invalidNALHeader(header)
                }
                units.append(NALUnit(range: unitStart ..< unitEnd, type: type))

                guard let nextStartCode else { return units }
                unitStart = nextStartCode.offset + nextStartCode.length
                guard unitStart < bytes.count else {
                    throw AndroidH264AnnexBConversionError.emptyNALUnit
                }
            }
        }
    }

    private func startCodeLength(
        in bytes: UnsafeBufferPointer<UInt8>,
        at offset: Int
    ) -> Int? {
        guard offset >= 0, offset + 2 < bytes.count,
              bytes[offset] == 0, bytes[offset + 1] == 0
        else { return nil }
        if offset + 3 < bytes.count, bytes[offset + 2] == 0, bytes[offset + 3] == 1 {
            return 4
        }
        return bytes[offset + 2] == 1 ? 3 : nil
    }

    private func makeAccessUnit(units: [NALUnit], payload: Data) throws -> Data {
        var outputSize = 0
        for unit in units {
            guard unit.range.count >= 2 else {
                throw AndroidH264AnnexBConversionError.truncatedNALUnit(type: unit.type)
            }
            outputSize = try checkedOutputSize(outputSize, adding: 4 + unit.range.count)
        }

        var result = Data(capacity: outputSize)
        for unit in units {
            appendBigEndian(UInt32(unit.range.count), to: &result)
            result.append(payload[unit.range])
        }
        return result
    }

    private func makeDecoderConfiguration(units: [NALUnit], payload: Data) throws -> Data {
        guard units.allSatisfy({ $0.type == 7 || $0.type == 8 }) else {
            let type = units.first(where: { $0.type != 7 && $0.type != 8 })?.type ?? 0
            throw AndroidH264AnnexBConversionError.unexpectedConfigurationNALUnit(type: type)
        }
        let sequenceParameterSets = units.filter { $0.type == 7 }
        let pictureParameterSets = units.filter { $0.type == 8 }
        guard !sequenceParameterSets.isEmpty else {
            throw AndroidH264AnnexBConversionError.missingSequenceParameterSet
        }
        guard !pictureParameterSets.isEmpty else {
            throw AndroidH264AnnexBConversionError.missingPictureParameterSet
        }
        guard sequenceParameterSets.count <= 31 else {
            throw AndroidH264AnnexBConversionError.tooManySequenceParameterSets(
                sequenceParameterSets.count
            )
        }
        guard pictureParameterSets.count <= Int(UInt8.max) else {
            throw AndroidH264AnnexBConversionError.tooManyPictureParameterSets(
                pictureParameterSets.count
            )
        }

        let firstSPS = sequenceParameterSets[0]
        guard firstSPS.range.count >= 5 else {
            throw AndroidH264AnnexBConversionError.truncatedNALUnit(type: firstSPS.type)
        }
        for unit in sequenceParameterSets + pictureParameterSets {
            let minimumLength = unit.type == 7 ? 5 : 2
            guard unit.range.count >= minimumLength else {
                throw AndroidH264AnnexBConversionError.truncatedNALUnit(type: unit.type)
            }
            guard unit.range.count <= Int(UInt16.max) else {
                throw AndroidH264AnnexBConversionError.parameterSetTooLarge(unit.range.count)
            }
        }

        let profile = payload[firstSPS.range.lowerBound + 1]
        let compatibility = payload[firstSPS.range.lowerBound + 2]
        let level = payload[firstSPS.range.lowerBound + 3]
        let highProfileFields = try highProfileFields(
            profile: profile,
            sps: payload[firstSPS.range]
        )

        var outputSize = 7
        for unit in sequenceParameterSets + pictureParameterSets {
            outputSize = try checkedOutputSize(outputSize, adding: 2 + unit.range.count)
        }
        if highProfileFields != nil {
            outputSize = try checkedOutputSize(outputSize, adding: 4)
        }

        var result = Data(capacity: outputSize)
        result.append(1) // configurationVersion
        result.append(profile)
        result.append(compatibility)
        result.append(level)
        result.append(0xFF) // reserved + lengthSizeMinusOne = 3 (four-byte NAL lengths)
        result.append(0xE0 | UInt8(sequenceParameterSets.count))
        for unit in sequenceParameterSets {
            appendBigEndian(UInt16(unit.range.count), to: &result)
            result.append(payload[unit.range])
        }
        result.append(UInt8(pictureParameterSets.count))
        for unit in pictureParameterSets {
            appendBigEndian(UInt16(unit.range.count), to: &result)
            result.append(payload[unit.range])
        }
        if let highProfileFields {
            result.append(0xFC | highProfileFields.chromaFormat)
            result.append(0xF8 | highProfileFields.bitDepthLumaMinusEight)
            result.append(0xF8 | highProfileFields.bitDepthChromaMinusEight)
            result.append(0) // numOfSequenceParameterSetExt
        }
        return result
    }

    private func highProfileFields(profile: UInt8, sps: Data.SubSequence) throws
        -> HighProfileFields?
    {
        let rbsp = try makeRBSP(from: sps.dropFirst())
        var reader = H264BitReader(bytes: rbsp)
        _ = try reader.readBits(8) // profile_idc
        _ = try reader.readBits(8) // constraint flags and reserved bits
        _ = try reader.readBits(8) // level_idc
        _ = try reader.readUnsignedExpGolomb() // seq_parameter_set_id
        guard Self.profilesWithConfigurationExtension.contains(profile) else { return nil }
        let chromaFormat = try reader.readUnsignedExpGolomb()
        guard chromaFormat <= 3 else {
            throw AndroidH264AnnexBConversionError.malformedSequenceParameterSet
        }
        if chromaFormat == 3 { _ = try reader.readBit() }
        let bitDepthLumaMinusEight = try reader.readUnsignedExpGolomb()
        let bitDepthChromaMinusEight = try reader.readUnsignedExpGolomb()
        guard bitDepthLumaMinusEight <= 4, bitDepthChromaMinusEight <= 4 else {
            throw AndroidH264AnnexBConversionError.malformedSequenceParameterSet
        }
        return HighProfileFields(
            chromaFormat: UInt8(chromaFormat),
            bitDepthLumaMinusEight: UInt8(bitDepthLumaMinusEight),
            bitDepthChromaMinusEight: UInt8(bitDepthChromaMinusEight)
        )
    }

    /// Internal for tests: the escaped SPS payload without its NAL header → its RBSP.
    func makeRBSP(from escapedBytes: Data.SubSequence) throws -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(escapedBytes.count)
        var zeroCount = 0
        let bytes = Array(escapedBytes)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if zeroCount >= 2, byte == 0x03 {
                guard index + 1 < bytes.count, bytes[index + 1] <= 0x03 else {
                    throw AndroidH264AnnexBConversionError.malformedSequenceParameterSet
                }
                // H.264 7.4.1: the emulation prevention byte ends the zero run, so `00 00 03 00 03`
                // is the RBSP `00 00 00 03`, not `00 00 00`.
                zeroCount = 0
                index += 1
                continue
            }
            result.append(byte)
            zeroCount = byte == 0 ? zeroCount + 1 : 0
            index += 1
        }
        return result
    }

    private func checkedOutputSize(_ current: Int, adding count: Int) throws -> Int {
        let (attempted, overflow) = current.addingReportingOverflow(count)
        guard !overflow, attempted <= maximumOutputBytes else {
            throw AndroidH264AnnexBConversionError.outputTooLarge(
                attempted: overflow ? Int.max : attempted,
                limit: maximumOutputBytes
            )
        }
        return attempted
    }

    private func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        for shift in stride(from: (MemoryLayout<T>.size - 1) * 8, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> T(shift)))
        }
    }

    private static let profilesWithConfigurationExtension: Set<UInt8> = [
        44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 144, 244,
    ]
}

enum AndroidH264AnnexBConversionError: Error, Sendable, Hashable {
    case emptyPayload
    case missingStartCode
    case emptyNALUnit
    case invalidNALHeader(UInt8)
    case truncatedNALUnit(type: UInt8)
    case unexpectedConfigurationNALUnit(type: UInt8)
    case missingSequenceParameterSet
    case missingPictureParameterSet
    case tooManySequenceParameterSets(Int)
    case tooManyPictureParameterSets(Int)
    case parameterSetTooLarge(Int)
    case malformedSequenceParameterSet
    case outputTooLarge(attempted: Int, limit: Int)
}

private struct H264BitReader {
    let bytes: [UInt8]
    var bitOffset = 0

    mutating func readBit() throws -> UInt8 {
        guard bitOffset < bytes.count * 8 else {
            throw AndroidH264AnnexBConversionError.malformedSequenceParameterSet
        }
        let byte = bytes[bitOffset / 8]
        let shift = 7 - (bitOffset % 8)
        bitOffset += 1
        return (byte >> UInt8(shift)) & 1
    }

    mutating func readBits(_ count: Int) throws -> UInt64 {
        guard count >= 0, count <= 64 else {
            throw AndroidH264AnnexBConversionError.malformedSequenceParameterSet
        }
        var value: UInt64 = 0
        for _ in 0 ..< count { value = (value << 1) | UInt64(try readBit()) }
        return value
    }

    mutating func readUnsignedExpGolomb() throws -> UInt64 {
        var leadingZeroBits = 0
        while try readBit() == 0 {
            leadingZeroBits += 1
            guard leadingZeroBits < 64 else {
                throw AndroidH264AnnexBConversionError.malformedSequenceParameterSet
            }
        }
        guard leadingZeroBits > 0 else { return 0 }
        let suffix = try readBits(leadingZeroBits)
        return ((UInt64(1) << UInt64(leadingZeroBits)) - 1) + suffix
    }
}
