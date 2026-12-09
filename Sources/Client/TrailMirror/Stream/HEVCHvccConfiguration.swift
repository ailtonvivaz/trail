import Foundation

public enum HEVCConfigurationError: Error, Equatable, Sendable {
    case truncated
    case unsupportedVersion
    case invalidNALLength
    case missingVPS
    case missingSPS
    case missingPPS
    case invalidParameterSet
}

/// A parsed HEVCDecoderConfigurationRecord (`hvcC`, ISO/IEC 14496-15), reduced to what a decoder
/// needs: the VPS/SPS/PPS NAL units and the NAL length-prefix size. The record carries no
/// dimensions; CoreMedia derives them from the SPS.
public struct HEVCHvccConfiguration: Equatable, Sendable {
    public static let vpsType: UInt8 = 32
    public static let spsType: UInt8 = 33
    public static let ppsType: UInt8 = 34

    /// Fixed part of the record: 22 bytes of profile/level/format fields, then `numOfArrays`.
    private static let lengthSizeOffset = 21
    private static let arrayCountOffset = 22
    private static let firstArrayOffset = 23

    /// Parameter sets in decoding order: every VPS, then every SPS, then every PPS.
    public let parameterSets: [Data]
    public let nalUnitHeaderLength: Int

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.firstArrayOffset else { throw HEVCConfigurationError.truncated }
        guard bytes[0] == 1 else { throw HEVCConfigurationError.unsupportedVersion }

        let headerLength = Int(bytes[Self.lengthSizeOffset] & 0b0000_0011) + 1
        guard headerLength == 1 || headerLength == 2 || headerLength == 4 else {
            throw HEVCConfigurationError.invalidNALLength
        }

        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        var cursor = Self.firstArrayOffset
        for _ in 0 ..< Int(bytes[Self.arrayCountOffset]) {
            guard cursor + 3 <= bytes.count else { throw HEVCConfigurationError.truncated }
            let arrayType = bytes[cursor] & 0b0011_1111
            let count = Int(bytes[cursor + 1]) << 8 | Int(bytes[cursor + 2])
            cursor += 3
            for _ in 0 ..< count {
                guard cursor + 2 <= bytes.count else { throw HEVCConfigurationError.truncated }
                let length = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
                cursor += 2
                guard length >= 2, cursor + length <= bytes.count else {
                    throw HEVCConfigurationError.truncated
                }
                let nal = Data(bytes[cursor ..< cursor + length])
                cursor += length
                // Other arrays (SEI, ...) are not decoder configuration; skip them.
                guard arrayType == Self.vpsType || arrayType == Self.spsType || arrayType == Self.ppsType
                else { continue }
                guard (nal[nal.startIndex] >> 1) & 0b0011_1111 == arrayType else {
                    throw HEVCConfigurationError.invalidParameterSet
                }
                switch arrayType {
                case Self.vpsType: vps.append(nal)
                case Self.spsType: sps.append(nal)
                default: pps.append(nal)
                }
            }
        }
        guard !vps.isEmpty else { throw HEVCConfigurationError.missingVPS }
        guard !sps.isEmpty else { throw HEVCConfigurationError.missingSPS }
        guard !pps.isEmpty else { throw HEVCConfigurationError.missingPPS }

        self.parameterSets = vps + sps + pps
        self.nalUnitHeaderLength = headerLength
    }
}
