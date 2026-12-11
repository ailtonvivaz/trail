import Foundation
import TrailRuntime

/// Reads AVCC (`avcC`, H.264) and HVCC (`hvcC`, HEVC) decoder configuration records and checks
/// AVCC length-prefixed access units: the bitstream framing every host's segment writer shares
/// (CoreMedia on the Mac, libavformat elsewhere), so no platform parses it twice.
package enum EncodedVideoConfiguration {
    /// The parameter sets (VPS/SPS/PPS, in that order) and the NAL length size a record declares.
    package struct ParameterSets: Sendable, Hashable {
        package let sets: [Data]
        package let nalUnitHeaderLength: Int
    }

    package static func parameterSets(codec: ScreenStreamCodec, configurationData: Data) throws -> ParameterSets {
        let parsed = switch codec {
        case .h264: try parseAVCC(configurationData)
        case .hevc: try parseHVCC(configurationData)
        }
        return ParameterSets(sets: parsed.parameterSets, nalUnitHeaderLength: parsed.headerLength)
    }

    package static func containsOnlyBoundedNALUnits(_ payload: Data, headerLength: Int) -> Bool {
        guard !payload.isEmpty, [1, 2, 4].contains(headerLength) else { return false }
        let bytes = [UInt8](payload)
        var cursor = 0
        var count = 0
        while cursor < bytes.count {
            guard cursor + headerLength <= bytes.count else { return false }
            var length = 0
            for index in 0 ..< headerLength {
                length = (length << 8) | Int(bytes[cursor + index])
            }
            cursor += headerLength
            guard length > 0, cursor + length <= bytes.count else { return false }
            cursor += length
            count += 1
        }
        return count > 0 && cursor == bytes.count
    }

    private static func parseAVCC(_ data: Data) throws -> (parameterSets: [Data], headerLength: Int) {
        let bytes = [UInt8](data)
        guard bytes.count >= 7,
              bytes[0] == 1,
              bytes[4] & 0b1111_1100 == 0b1111_1100,
              bytes[5] & 0b1110_0000 == 0b1110_0000
        else {
            throw invalidConfig("Invalid H.264 avcC decoder configuration record.")
        }
        let headerLength = Int(bytes[4] & 0b0000_0011) + 1
        guard headerLength == 1 || headerLength == 2 || headerLength == 4 else {
            throw invalidConfig("Unsupported H.264 NAL length size.")
        }
        var cursor = 6
        let spsCount = Int(bytes[5] & 0b0001_1111)
        guard spsCount > 0 else { throw invalidConfig("H.264 avcC record is missing SPS.") }
        var sets: [Data] = []
        for _ in 0 ..< spsCount {
            let set = try readLengthPrefixed(bytes, cursor: &cursor)
            guard set.first.map({ $0 & 0x1f }) == 7 else {
                throw invalidConfig("H.264 avcC record contains a non-SPS unit in the SPS list.")
            }
            sets.append(set)
        }
        guard cursor < bytes.count else { throw invalidConfig("H.264 avcC record is truncated before PPS.") }
        let ppsCount = Int(bytes[cursor])
        cursor += 1
        guard ppsCount > 0 else { throw invalidConfig("H.264 avcC record is missing PPS.") }
        for _ in 0 ..< ppsCount {
            let set = try readLengthPrefixed(bytes, cursor: &cursor)
            guard set.first.map({ $0 & 0x1f }) == 8 else {
                throw invalidConfig("H.264 avcC record contains a non-PPS unit in the PPS list.")
            }
            sets.append(set)
        }
        return (sets, headerLength)
    }

    private static func parseHVCC(_ data: Data) throws -> (parameterSets: [Data], headerLength: Int) {
        let vpsType: UInt8 = 32
        let spsType: UInt8 = 33
        let ppsType: UInt8 = 34
        let bytes = [UInt8](data)
        guard bytes.count >= 23, bytes[0] == 1 else {
            throw invalidConfig("Invalid HEVC hvcC decoder configuration record.")
        }
        let headerLength = Int(bytes[21] & 0b0000_0011) + 1
        guard headerLength == 1 || headerLength == 2 || headerLength == 4 else {
            throw invalidConfig("Unsupported HEVC NAL length size.")
        }
        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        var cursor = 23
        for _ in 0 ..< Int(bytes[22]) {
            guard cursor + 3 <= bytes.count else {
                throw invalidConfig("HEVC hvcC record is truncated in NAL array header.")
            }
            let arrayType = bytes[cursor] & 0b0011_1111
            let count = Int(bytes[cursor + 1]) << 8 | Int(bytes[cursor + 2])
            cursor += 3
            for _ in 0 ..< count {
                let nal = try readLengthPrefixed(bytes, cursor: &cursor)
                guard nal.count >= 2 else {
                    throw invalidConfig("HEVC hvcC parameter set is truncated.")
                }
                guard arrayType == vpsType || arrayType == spsType || arrayType == ppsType else { continue }
                guard (nal[nal.startIndex] >> 1) & 0b0011_1111 == arrayType else {
                    throw invalidConfig("HEVC hvcC parameter set NAL type does not match its array.")
                }
                switch arrayType {
                case vpsType: vps.append(nal)
                case spsType: sps.append(nal)
                default: pps.append(nal)
                }
            }
        }
        guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else {
            throw invalidConfig("HEVC hvcC record is missing VPS, SPS or PPS.")
        }
        return (vps + sps + pps, headerLength)
    }

    private static func readLengthPrefixed(_ bytes: [UInt8], cursor: inout Int) throws -> Data {
        guard cursor + 2 <= bytes.count else { throw invalidConfig("Decoder configuration parameter set is truncated.") }
        let length = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
        cursor += 2
        guard length > 0, cursor + length <= bytes.count else {
            throw invalidConfig("Decoder configuration parameter set length is out of bounds.")
        }
        defer { cursor += length }
        return Data(bytes[cursor ..< cursor + length])
    }

    private static func invalidConfig(_ message: String) -> TrailError {
        TrailError(code: .protocolMismatch, message: message)
    }
}
