import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

struct AndroidLogBackfillParser: Sendable {
    enum FollowLineResult: Sendable {
        case entry(LogEntry)
        case ignored
        case malformed
        case oversized
    }

    func parse(
        _ output: String,
        request: LogBackfillRequest,
        maximumRawLineBytes: Int = LogBackfillLimits.maximumRawLineBytes,
    ) -> LogBackfillProviderPayload {
        var accepted = AndroidBoundedLogEntryBuffer(capacity: request.limit)
        var malformedCount = 0
        var oversizedCount = 0

        var framer = AndroidLogLineFramer(maximumLineBytes: maximumRawLineBytes)
        let bytes = Array(output.utf8)
        let framed = bytes.withUnsafeBufferPointer { framer.consume($0) } + framer.finish()
        for event in framed {
            switch event {
            case let .line(raw):
                switch parseFollowLine(raw, maximumRawLineBytes: maximumRawLineBytes) {
                case let .entry(entry):
                    accepted.append(entry)
                case .ignored:
                    break
                case .malformed:
                    malformedCount = saturatedIncrement(malformedCount)
                case .oversized:
                    oversizedCount = saturatedIncrement(oversizedCount)
                }
            case .oversized:
                oversizedCount = saturatedIncrement(oversizedCount)
            }
        }

        let resultLimitedCount = accepted.discardedCount
        let entries = accepted.entries
        let droppedCount = saturatedSum(malformedCount, oversizedCount, resultLimitedCount)
        return LogBackfillProviderPayload(
            entries: entries,
            truncated: droppedCount > 0,
            droppedLineCount: droppedCount,
            diagnostics: diagnostics(
                malformedCount: malformedCount,
                oversizedCount: oversizedCount,
                resultLimitedCount: resultLimitedCount,
            ),
        )
    }

    func parseFollowLine(
        _ raw: String,
        maximumRawLineBytes: Int = LogBackfillLimits.maximumRawLineBytes,
    ) -> FollowLineResult {
        let line = raw.last == "\r" ? String(raw.dropLast()) : raw
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .ignored
        }
        guard line.lengthOfBytes(using: .utf8) <= maximumRawLineBytes else {
            return .oversized
        }
        if line.hasPrefix("--------- beginning of ") {
            return .ignored
        }

        if let parsed = Self.parseThreadtime(line) {
            guard fitsPublicLimits(parsed) else { return .oversized }
            return .entry(LogEntry(
                raw: line,
                severity: severity(sourceLevel: parsed.level),
                sourceTimestamp: parsed.timestamp,
                sourceLevel: parsed.level,
                message: parsed.message,
                tag: parsed.tag.isEmpty ? nil : parsed.tag,
                processID: parsed.processID,
                threadID: parsed.threadID,
            ))
        }
        if let parsed = Self.parseBrief(line) {
            guard parsed.message.lengthOfBytes(using: .utf8)
                <= LogBackfillLimits.maximumMessageBytes,
                parsed.tag.lengthOfBytes(using: .utf8) <= LogBackfillLimits.maximumTagBytes
            else { return .oversized }
            return .entry(LogEntry(
                raw: line,
                severity: severity(sourceLevel: parsed.level),
                sourceLevel: parsed.level,
                message: parsed.message,
                tag: parsed.tag.isEmpty ? nil : parsed.tag,
            ))
        }

        // Android stack traces and native continuation lines do not repeat the threadtime
        // prefix. The Node oracle deliberately keeps these as entries; dropping them would erase
        // the most useful part of an exception. Preserve the raw line and classify its text.
        guard line.lengthOfBytes(using: .utf8) <= LogBackfillLimits.maximumMessageBytes else {
            return .oversized
        }
        return .entry(LogEntry(
            raw: line,
            severity: severity(message: line),
            message: line,
        ))
    }

    private struct ParsedThreadtime {
        let timestamp: String
        let processID: Int
        let threadID: Int
        let level: String
        let tag: String
        let message: String
    }

    /// Parses Android's stable `logcat -v threadtime` representation without regex backtracking.
    /// The tag may contain spaces, while the message may contain any text including colons.
    private static func parseThreadtime(_ line: String) -> ParsedThreadtime? {
        let bytes = Array(line.utf8)
        var cursor = 0

        skipSpaces(bytes, cursor: &cursor)
        guard let date = takeToken(bytes, cursor: &cursor), isLogcatDate(date)
        else { return nil }
        skipSpaces(bytes, cursor: &cursor)
        guard let time = takeToken(bytes, cursor: &cursor), isLogcatTime(time) else { return nil }
        skipSpaces(bytes, cursor: &cursor)
        guard let processText = takeToken(bytes, cursor: &cursor),
              let processID = Int(processText), processID >= 0
        else { return nil }
        skipSpaces(bytes, cursor: &cursor)
        guard let threadText = takeToken(bytes, cursor: &cursor),
              let threadID = Int(threadText), threadID >= 0
        else { return nil }
        skipSpaces(bytes, cursor: &cursor)
        guard let level = takeToken(bytes, cursor: &cursor), level.utf8.count == 1 else {
            return nil
        }
        skipSpaces(bytes, cursor: &cursor)
        guard cursor < bytes.count,
              let separator = bytes[cursor...].firstIndex(of: 0x3A)
        else { return nil }

        let tagBytes = bytes[cursor ..< separator]
        let tag = String(decoding: tagBytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        cursor = separator + 1
        if cursor < bytes.count, bytes[cursor] == 0x20 { cursor += 1 }
        let message = String(decoding: bytes[cursor...], as: UTF8.self)
        return ParsedThreadtime(
            timestamp: date + " " + time,
            processID: processID,
            threadID: threadID,
            level: level,
            tag: tag,
            message: message,
        )
    }

    private static func skipSpaces(_ bytes: [UInt8], cursor: inout Int) {
        while cursor < bytes.count, bytes[cursor] == 0x20 {
            cursor += 1
        }
    }

    private static func takeToken(_ bytes: [UInt8], cursor: inout Int) -> String? {
        guard cursor < bytes.count else { return nil }
        let start = cursor
        while cursor < bytes.count, bytes[cursor] != 0x20 {
            cursor += 1
        }
        guard cursor > start else { return nil }
        return String(decoding: bytes[start ..< cursor], as: UTF8.self)
    }

    private static func isLogcatDate(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        switch bytes.count {
        case 5:
            return bytes[2] == 0x2D && digits(bytes, excluding: [2])
        case 10:
            return bytes[4] == 0x2D && bytes[7] == 0x2D
                && digits(bytes, excluding: [4, 7])
        default:
            return false
        }
    }

    private static func isLogcatTime(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 12,
              bytes[2] == 0x3A,
              bytes[5] == 0x3A,
              bytes[8] == 0x2E
        else { return false }
        return digits(bytes, excluding: [2, 5, 8])
    }

    private static func digits(_ bytes: [UInt8], excluding indexes: Set<Int>) -> Bool {
        bytes.enumerated().allSatisfy { index, byte in
            indexes.contains(index) || (0x30 ... 0x39).contains(byte)
        }
    }

    private static func parseBrief(_ line: String) -> (
        level: String,
        tag: String,
        message: String
    )? {
        let bytes = Array(line.utf8)
        guard bytes.count >= 4,
              bytes[1] == 0x2F,
              let open = bytes[2...].firstIndex(of: 0x28),
              let close = bytes[open...].firstIndex(of: 0x29),
              close + 1 < bytes.count,
              bytes[close + 1] == 0x3A
        else { return nil }
        let processText = String(decoding: bytes[open + 1 ..< close], as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        guard Int(processText).map({ $0 >= 0 }) == true else { return nil }
        let level = String(decoding: bytes[0 ... 0], as: UTF8.self)
        let tag = String(decoding: bytes[2 ..< open], as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        var messageStart = close + 2
        if messageStart < bytes.count, bytes[messageStart] == 0x20 { messageStart += 1 }
        return (
            level,
            tag,
            String(decoding: bytes[messageStart...], as: UTF8.self),
        )
    }

    private func severity(sourceLevel: String) -> LogSeverity {
        switch sourceLevel.uppercased() {
        case "A", "F": .critical
        case "E": .error
        case "W": .warning
        case "I": .info
        case "D": .debug
        case "V": .trace
        default: .unknown
        }
    }

    private func severity(message: String) -> LogSeverity {
        let words = message.lowercased().split { !$0.isLetter }
        if words.contains(where: {
            ["error", "fault", "fatal", "exception"].contains(String($0))
        }) {
            return .error
        }
        if words.contains(where: { $0 == "warn" || $0 == "warning" }) { return .warning }
        if words.contains("debug") { return .debug }
        return .info
    }

    private func fitsPublicLimits(_ parsed: ParsedThreadtime) -> Bool {
        parsed.timestamp.lengthOfBytes(using: .utf8)
            <= LogBackfillLimits.maximumSourceTimestampBytes
            && parsed.level.lengthOfBytes(using: .utf8)
            <= LogBackfillLimits.maximumSourceLevelBytes
            && parsed.message.lengthOfBytes(using: .utf8)
            <= LogBackfillLimits.maximumMessageBytes
            && parsed.tag.lengthOfBytes(using: .utf8)
            <= LogBackfillLimits.maximumTagBytes
    }

    private func diagnostics(
        malformedCount: Int,
        oversizedCount: Int,
        resultLimitedCount: Int,
    ) -> [SafeDiagnostic] {
        var result: [SafeDiagnostic] = []
        if malformedCount > 0 {
            result.append(SafeDiagnostic(
                code: "android_log_lines_malformed",
                message: "Some Android logcat lines did not use the threadtime format.",
                fields: [.init(key: "count", value: String(malformedCount))],
            ))
        }
        if oversizedCount > 0 {
            result.append(SafeDiagnostic(
                code: "android_log_lines_oversized",
                message: "Some Android logcat lines exceeded the supported size limit.",
                fields: [.init(key: "count", value: String(oversizedCount))],
            ))
        }
        if resultLimitedCount > 0 {
            result.append(SafeDiagnostic(
                code: "android_log_result_limited",
                message: "Some older Android logcat lines were omitted to honor the requested limit.",
                fields: [.init(key: "count", value: String(resultLimitedCount))],
            ))
        }
        return result
    }

    private func saturatedIncrement(_ value: Int) -> Int {
        value == Int.max ? Int.max : value + 1
    }

    private func saturatedSum(_ values: Int...) -> Int {
        values.reduce(0) { partial, next in
            guard next > 0 else { return partial }
            return partial > Int.max - next ? Int.max : partial + next
        }
    }
}

private struct AndroidBoundedLogEntryBuffer {
    private var storage: [LogEntry?]
    private var nextIndex = 0
    private var retainedCount = 0
    private(set) var discardedCount = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        storage = Array(repeating: nil, count: capacity)
    }

    mutating func append(_ entry: LogEntry) {
        if retainedCount == storage.count {
            discardedCount = discardedCount == Int.max ? Int.max : discardedCount + 1
        } else {
            retainedCount += 1
        }
        storage[nextIndex] = entry
        nextIndex = nextIndex + 1 == storage.count ? 0 : nextIndex + 1
    }

    var entries: [LogEntry] {
        let startIndex = retainedCount == storage.count ? nextIndex : 0
        return (0 ..< retainedCount).map { offset in
            storage[(startIndex + offset) % storage.count]!
        }
    }
}
