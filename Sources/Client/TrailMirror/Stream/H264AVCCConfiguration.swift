import Foundation

public enum H264ConfigurationError: Error, Equatable, Sendable {
    case truncated
    case unsupportedVersion
    case invalidReservedBits
    case invalidNALLength
    case missingSPS
    case missingPPS
    case invalidParameterSet
}

public struct H264AVCCConfiguration: Equatable, Sendable {
    public let parameterSets: [Data]
    public let nalUnitHeaderLength: Int

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 7 else { throw H264ConfigurationError.truncated }
        guard bytes[0] == 1 else { throw H264ConfigurationError.unsupportedVersion }
        guard bytes[4] & 0b1111_1100 == 0b1111_1100,
              bytes[5] & 0b1110_0000 == 0b1110_0000
        else { throw H264ConfigurationError.invalidReservedBits }

        let headerLength = Int(bytes[4] & 0b0000_0011) + 1
        guard headerLength == 1 || headerLength == 2 || headerLength == 4 else {
            throw H264ConfigurationError.invalidNALLength
        }

        var cursor = 6
        let spsCount = Int(bytes[5] & 0b0001_1111)
        guard spsCount > 0 else { throw H264ConfigurationError.missingSPS }
        var sets: [Data] = []
        for _ in 0 ..< spsCount {
            let set = try Self.readParameterSet(bytes, cursor: &cursor)
            guard set.first.map({ $0 & 0x1f }) == 7 else {
                throw H264ConfigurationError.invalidParameterSet
            }
            sets.append(set)
        }
        guard cursor < bytes.count else { throw H264ConfigurationError.truncated }
        let ppsCount = Int(bytes[cursor])
        cursor += 1
        guard ppsCount > 0 else { throw H264ConfigurationError.missingPPS }
        for _ in 0 ..< ppsCount {
            let set = try Self.readParameterSet(bytes, cursor: &cursor)
            guard set.first.map({ $0 & 0x1f }) == 8 else {
                throw H264ConfigurationError.invalidParameterSet
            }
            sets.append(set)
        }

        self.parameterSets = sets
        self.nalUnitHeaderLength = headerLength
    }

    private static func readParameterSet(
        _ bytes: [UInt8],
        cursor: inout Int
    ) throws -> Data {
        guard cursor + 2 <= bytes.count else { throw H264ConfigurationError.truncated }
        let length = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
        cursor += 2
        guard length > 0, cursor + length <= bytes.count else {
            throw H264ConfigurationError.truncated
        }
        defer { cursor += length }
        return Data(bytes[cursor ..< cursor + length])
    }
}

