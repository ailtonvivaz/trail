import Foundation
import TrailTools

enum AndroidAppDataMMKVReader {
    struct ParseResult: Sendable, Hashable {
        let entries: [AppDataEntry]
        let truncated: Bool
    }

    static let unreadableNote =
        "MMKV is encrypted, corrupt, or uses an unsupported on-disk format."

    static func parse(_ data: Data) throws -> ParseResult {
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

    private static func parseBody(_ data: Data, start: Int) throws -> ParseResult {
        guard data.count >= start + 2 else { throw MMKVError.invalid("file too small") }
        let declaredSize = Int(readUInt32LE(data, at: 0))
        let end = min(start + declaredSize, data.count)
        var values: [String: (value: String, type: String?, truncated: Bool)] = [:]
        var truncated = false
        var position = start
        while position < end {
            try Task.checkCancellation()
            let keyHeader = try readVarint(data, at: position, end: end)
            if keyHeader.value == 0 { break }
            let keyEnd = keyHeader.next + keyHeader.value
            guard keyEnd <= end,
                  let key = String(data: data[keyHeader.next ..< keyEnd], encoding: .utf8),
                  key.utf8.count <= AppDataLimits.maximumNameBytes,
                  key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { throw MMKVError.invalid("invalid key") }
            let valueHeader = try readVarint(data, at: keyEnd, end: end)
            let valueEnd = valueHeader.next + valueHeader.value
            guard valueEnd <= end else { throw MMKVError.invalid("value overrun") }
            if valueHeader.value == 0 {
                values.removeValue(forKey: key)
            } else {
                if values[key] == nil, values.count >= AppDataLimits.maximumEntriesPerGroup {
                    truncated = true
                } else {
                    let valueBytes = data[valueHeader.next ..< valueEnd]
                    let boundedBytes = Data(
                        valueBytes.prefix(AppDataLimits.maximumCellBytes + 10),
                    )
                    values[key] = try decodeValue(
                        boundedBytes,
                        originalByteCount: valueHeader.value,
                    )
                }
            }
            position = valueEnd
        }
        guard !values.isEmpty || declaredSize <= 8 else { throw MMKVError.invalid("no entries") }
        let entries = values.keys.sorted().map { key in
            let decoded = values[key]!
            let bounded = AndroidAppDataTextLimit.truncate(decoded.value)
            let entryTruncated = decoded.truncated || bounded.truncated
            truncated = truncated || entryTruncated
            return AppDataEntry(
                key: key,
                value: bounded.value,
                type: decoded.type,
                truncated: entryTruncated,
            )
        }
        return ParseResult(entries: entries, truncated: truncated)
    }

    private static func decodeValue(
        _ data: Data,
        originalByteCount: Int,
    ) throws -> (value: String, type: String?, truncated: Bool) {
        guard originalByteCount > 0 else { return ("", "empty", false) }
        if let length = try? readVarint(data, at: 0, end: data.count),
           length.value == originalByteCount - length.next,
           let decoded = boundedUTF8(
               Data(data.dropFirst(length.next)),
               originalByteCount: length.value,
           ),
           !containsUnsupportedControls(decoded.value)
        {
            return (decoded.value, "string", decoded.truncated)
        }
        if originalByteCount == 1, data[0] == 0 || data[0] == 1 {
            return (data[0] == 1 ? "true" : "false", "bool", false)
        }
        if originalByteCount <= 10,
           let number = try? readVarint(data, at: 0, end: originalByteCount),
           number.next == originalByteCount
        {
            return (String(number.value), "int", false)
        }
        if let decoded = boundedUTF8(data, originalByteCount: originalByteCount),
           !containsUnsupportedControls(decoded.value)
        {
            return (decoded.value, "string", decoded.truncated)
        }
        let preview = data.prefix(32).map { String(format: "%02x", $0) }.joined()
        return (
            "0x\(preview)\(originalByteCount > 32 ? "…" : "") (\(originalByteCount) bytes)",
            "bytes",
            false,
        )
    }

    private static func readVarint(
        _ data: Data,
        at position: Int,
        end: Int,
    ) throws -> (value: Int, next: Int) {
        var value = 0
        var shift = 0
        var next = position
        while true {
            guard next < end, shift <= 35 else { throw MMKVError.invalid("varint overrun") }
            let byte = Int(data[next])
            value += (byte & 0x7F) << shift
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

    private static func boundedUTF8(
        _ data: Data,
        originalByteCount: Int,
    ) -> (value: String, truncated: Bool)? {
        guard originalByteCount > AppDataLimits.maximumCellBytes else {
            guard data.count >= originalByteCount,
                  let value = String(
                      data: data.prefix(originalByteCount),
                      encoding: .utf8,
                  )
            else { return nil }
            return (value, false)
        }

        let suffix = Data("…".utf8)
        var prefix = Data(data.prefix(AppDataLimits.maximumCellBytes - suffix.count))
        while String(data: prefix, encoding: .utf8) == nil, !prefix.isEmpty {
            prefix.removeLast()
        }
        guard let value = String(data: prefix, encoding: .utf8) else { return nil }
        return (value + "…", true)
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
