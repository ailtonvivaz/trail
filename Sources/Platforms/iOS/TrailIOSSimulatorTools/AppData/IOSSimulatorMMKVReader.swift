import Foundation
import TrailTools

enum IOSSimulatorMMKVReader {
    static func parse(_ data: Data) throws -> [AppDataEntry] {
        do {
            return try parseBody(data, start: 4)
        } catch let firstError {
            do {
                return try parseBody(data, start: 8)
            } catch {
                throw firstError
            }
        }
    }

    private static func parseBody(_ data: Data, start: Int) throws -> [AppDataEntry] {
        guard data.count >= start + 2 else { throw MMKVError.invalid("file too small") }
        let declaredSize = Int(readUInt32LE(data, at: 0))
        let end = min(start + declaredSize, data.count)
        var values: [String: (value: String, type: String?)] = [:]
        var position = start
        while position < end {
            try Task.checkCancellation()
            let keyHeader = try readVarint(data, at: position, end: end)
            if keyHeader.value == 0 { break }
            let keyEnd = keyHeader.next + keyHeader.value
            guard keyEnd <= end,
                  let key = String(data: data[keyHeader.next ..< keyEnd], encoding: .utf8),
                  key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { throw MMKVError.invalid("invalid key") }
            let valueHeader = try readVarint(data, at: keyEnd, end: end)
            let valueEnd = valueHeader.next + valueHeader.value
            guard valueEnd <= end else { throw MMKVError.invalid("value overrun") }
            if valueHeader.value == 0 {
                values.removeValue(forKey: key)
            } else {
                values[key] = try decodeValue(Data(data[valueHeader.next ..< valueEnd]))
            }
            position = valueEnd
        }
        guard !values.isEmpty || declaredSize <= 8 else { throw MMKVError.invalid("no entries") }
        return values.keys.sorted().map { key in
            let decoded = values[key]!
            let bounded = AppDataTextLimit.truncate(decoded.value)
            return AppDataEntry(
                key: key,
                value: bounded.value,
                type: decoded.type,
                truncated: bounded.truncated
            )
        }
    }

    private static func decodeValue(_ data: Data) throws -> (value: String, type: String?) {
        guard !data.isEmpty else { return ("", "empty") }
        if let length = try? readVarint(data, at: 0, end: data.count),
           length.value == data.count - length.next,
           let text = strictUTF8(Data(data[length.next...])),
           !containsUnsupportedControls(text)
        {
            return (text, "string")
        }
        if data.count == 1, data[0] == 0 || data[0] == 1 {
            return (data[0] == 1 ? "true" : "false", "bool")
        }
        if data.count <= 10,
           let number = try? readVarint(data, at: 0, end: data.count),
           number.next == data.count
        {
            return (String(number.value), "int")
        }
        if let text = strictUTF8(data), !containsUnsupportedControls(text) {
            return (text, "string")
        }
        let preview = data.prefix(32).map { String(format: "%02x", $0) }.joined()
        return ("0x\(preview)\(data.count > 32 ? "…" : "") (\(data.count) bytes)", "bytes")
    }

    private static func readVarint(
        _ data: Data,
        at position: Int,
        end: Int
    ) throws -> (value: Int, next: Int) {
        var value = 0
        var shift = 0
        var next = position
        while true {
            guard next < end, shift <= 35 else { throw MMKVError.invalid("varint overrun") }
            let byte = Int(data[next])
            value += (byte & 0x7f) << shift
            next += 1
            if byte & 0x80 == 0 { return (value, next) }
            shift += 7
        }
    }

    private static func readUInt32LE(_ data: Data, at index: Int) -> UInt32 {
        UInt32(data[index])
            | UInt32(data[index + 1]) << 8
            | UInt32(data[index + 2]) << 16
            | UInt32(data[index + 3]) << 24
    }

    private static func strictUTF8(_ data: Data) -> String? {
        String(data: data, encoding: .utf8)
    }

    private static func containsUnsupportedControls(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 && scalar != "\n" && scalar != "\r" && scalar != "\t"
        }
    }

    private struct MMKVError: Error {
        let message: String
        static func invalid(_ message: String) -> MMKVError { MMKVError(message: message) }
    }
}
