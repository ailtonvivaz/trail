import Foundation

/// Turns an encoder's Annex B access unit (NAL units behind `00 00 01` / `00 00 00 01` start codes,
/// as libavcodec writes them) into the AVCC form Trail sends: 4-byte big-endian lengths, parameter
/// sets lifted out into the `avcC` record and access-unit delimiters dropped.
package enum H264AnnexB {
    package struct AccessUnit: Sendable, Hashable {
        /// Slices and SEI, each behind a 4-byte length.
        package let payload: Data
        package let sequenceParameterSets: [Data]
        package let pictureParameterSets: [Data]
        package let containsIDR: Bool
    }

    package static let avccLengthSize = 4

    /// The NAL units between start codes, without the start codes. Empty units are skipped.
    package static func nalUnits(in bytes: Data) -> [Data] {
        let buffer = [UInt8](bytes)
        var units: [Data] = []
        var start: Int?
        var index = 0
        while index + 2 < buffer.count {
            if buffer[index] == 0, buffer[index + 1] == 0, buffer[index + 2] == 1 {
                if let start {
                    // A 4-byte start code leaves one zero before the 3-byte one: trailing zeros
                    // belong to the next start code, not to this unit.
                    var end = index
                    while end > start, buffer[end - 1] == 0 { end -= 1 }
                    if end > start { units.append(Data(buffer[start ..< end])) }
                }
                index += 3
                start = index
            } else {
                index += 1
            }
        }
        if let start, start < buffer.count {
            units.append(Data(buffer[start ..< buffer.count]))
        }
        return units
    }

    package static func accessUnit(from bytes: Data) -> AccessUnit {
        var payload = Data()
        var sequenceParameterSets: [Data] = []
        var pictureParameterSets: [Data] = []
        var containsIDR = false
        for unit in nalUnits(in: bytes) {
            guard let header = unit.first else { continue }
            switch header & 0x1F {
            case 7: sequenceParameterSets.append(unit)
            case 8: pictureParameterSets.append(unit)
            case 9: continue
            default:
                if header & 0x1F == 5 { containsIDR = true }
                let length = UInt32(unit.count)
                payload.append(UInt8(truncatingIfNeeded: length >> 24))
                payload.append(UInt8(truncatingIfNeeded: length >> 16))
                payload.append(UInt8(truncatingIfNeeded: length >> 8))
                payload.append(UInt8(truncatingIfNeeded: length))
                payload.append(unit)
            }
        }
        return AccessUnit(
            payload: payload,
            sequenceParameterSets: sequenceParameterSets,
            pictureParameterSets: pictureParameterSets,
            containsIDR: containsIDR
        )
    }
}
