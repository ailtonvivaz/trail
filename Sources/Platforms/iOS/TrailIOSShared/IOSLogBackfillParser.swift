import CoreFoundation
import Foundation
import TrailRuntime
import TrailTools

/// Parses bounded `log show --style ndjson` output into Trail's neutral log model.
///
/// Parsing never normalizes or regenerates `raw`: when an entry is accepted, its raw
/// value is exactly the line retained by the native tail reader. Invalid or too-large
/// records are deliberately omitted rather than leaking an unbounded source field past
/// the Tool boundary.
public struct IOSLogBackfillParser: Sendable {
    public init() {}

    public enum FollowLineResult {
        case entry(LogEntry)
        case ignored
        case malformed
        case oversized
    }

    public func parseFollowLine(
        _ raw: String,
        maximumRawLineBytes: Int
    ) -> FollowLineResult {
        switch parseEntry(raw, maximumRawLineBytes: maximumRawLineBytes) {
        case let .accepted(entry): .entry(entry)
        case .ignoredControl: .ignored
        case .malformed: .malformed
        case .oversized: .oversized
        }
    }

    public func parse(
        retainedLines: [String],
        request: LogBackfillRequest,
        maxLineBytes: Int,
        tailDiscardedLineCount: Int
    ) -> LogBackfillProviderPayload {
        var entries: [LogEntry] = []
        entries.reserveCapacity(min(retainedLines.count, request.limit))

        var malformedLineCount = 0
        var oversizedLineCount = 0
        let maximumRawLineBytes = min(max(1, maxLineBytes), LogBackfillLimits.maximumRawLineBytes)

        for raw in retainedLines {
            switch parseEntry(raw, maximumRawLineBytes: maximumRawLineBytes) {
            case let .accepted(entry):
                entries.append(entry)
            case .ignoredControl:
                break
            case .malformed:
                malformedLineCount += 1
            case .oversized:
                oversizedLineCount += 1
            }
        }

        let selectedEntries = Array(entries.suffix(request.limit))
        let resultLimitedLineCount = entries.count - selectedEntries.count
        let droppedLineCount = saturatedSum(
            tailDiscardedLineCount,
            malformedLineCount,
            oversizedLineCount,
            resultLimitedLineCount
        )
        return LogBackfillProviderPayload(
            entries: selectedEntries,
            truncated: droppedLineCount > 0,
            droppedLineCount: droppedLineCount,
            diagnostics: diagnostics(
                tailDiscardedLineCount: tailDiscardedLineCount,
                malformedLineCount: malformedLineCount,
                oversizedLineCount: oversizedLineCount,
                resultLimitedLineCount: resultLimitedLineCount
            )
        )
    }

    private enum EntryOutcome {
        case accepted(LogEntry)
        case ignoredControl
        case malformed
        case oversized
    }

    private func parseEntry(
        _ raw: String,
        maximumRawLineBytes: Int
    ) -> EntryOutcome {
        guard !raw.isEmpty,
              raw.lengthOfBytes(using: .utf8) <= maximumRawLineBytes,
              let data = raw.data(using: .utf8)
        else {
            return raw.lengthOfBytes(using: .utf8) > maximumRawLineBytes
                ? .oversized
                : .malformed
        }

        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data)
        } catch {
            return .malformed
        }
        guard let object = decoded as? [String: Any] else {
            return .malformed
        }
        if isTerminalSummaryControlRecord(object) || isOwnLogShowAcquisitionEvent(object) {
            return .ignoredControl
        }

        let sourceTimestamp = string(in: object, keys: [
            "timestamp", "date", "time", "machTimestamp",
        ])
        let sourceLevel = string(in: object, keys: [
            "messageType", "level", "priority", "type",
        ])
        let message = string(in: object, keys: [
            "eventMessage", "message", "composedMessage", "msg", "text",
        ]) ?? ""
        let process = string(in: object, keys: [
            "process", "processName", "sender",
        ]) ?? basename(string(in: object, keys: ["processImagePath", "senderImagePath"]))
        let subsystem = string(in: object, keys: ["subsystem"])
        let category = string(in: object, keys: ["category"])
        let explicitTag = string(in: object, keys: ["tag"])
        let tag = subsystem ?? category ?? explicitTag ?? process
        let processID = integer(in: object, keys: [
            "processIdentifier", "processID", "pid", "processId",
        ])
        let threadID = integer(in: object, keys: [
            "threadIdentifier", "threadID", "tid", "threadId",
        ])

        guard fitsPublicLimits(
            sourceTimestamp: sourceTimestamp,
            sourceLevel: sourceLevel,
            message: message,
            tag: tag,
            process: process,
            subsystem: subsystem,
            category: category
        ) else {
            return .oversized
        }

        return .accepted(
            LogEntry(
                raw: raw,
                severity: severity(sourceLevel: sourceLevel),
                sourceTimestamp: sourceTimestamp,
                sourceLevel: sourceLevel,
                message: message,
                tag: tag,
                process: process,
                subsystem: subsystem,
                category: category,
                processID: processID,
                threadID: threadID
            )
        )
    }

    private func diagnostics(
        tailDiscardedLineCount: Int,
        malformedLineCount: Int,
        oversizedLineCount: Int,
        resultLimitedLineCount: Int
    ) -> [SafeDiagnostic] {
        var result: [SafeDiagnostic] = []
        if tailDiscardedLineCount > 0 {
            result.append(
                SafeDiagnostic(
                    code: "ios_simulator_log_tail_truncated",
                    message: "Some log lines were omitted by the bounded native log reader.",
                    fields: [.init(key: "count", value: String(tailDiscardedLineCount))]
                )
            )
        }
        if malformedLineCount > 0 {
            result.append(
                SafeDiagnostic(
                    code: "ios_simulator_log_lines_malformed",
                    message: "Some iOS Simulator log lines were not valid NDJSON records.",
                    fields: [.init(key: "count", value: String(malformedLineCount))]
                )
            )
        }
        if oversizedLineCount > 0 {
            result.append(
                SafeDiagnostic(
                    code: "ios_simulator_log_lines_oversized",
                    message: "Some iOS Simulator log lines exceeded the supported size limit.",
                    fields: [.init(key: "count", value: String(oversizedLineCount))]
                )
            )
        }
        if resultLimitedLineCount > 0 {
            result.append(
                SafeDiagnostic(
                    code: "ios_simulator_log_result_limited",
                    message: "Some older log lines were omitted to honor the requested limit.",
                    fields: [.init(key: "count", value: String(resultLimitedLineCount))]
                )
            )
        }
        return result
    }

    private func string(
        in object: [String: Any],
        keys: [String]
    ) -> String? {
        for key in keys {
            if let value = object[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// `log show --style ndjson` appends one terminal summary such as
    /// `{"count":21283,"finished":1}`. It is protocol control data, not a log entry.
    ///
    /// Requiring exactly those two numeric keys makes this deliberately conservative:
    /// an actual event that happens to include `count` and `finished` is still parsed
    /// whenever it includes its own event/message/timestamp/process field (or any other
    /// payload field).
    private func isTerminalSummaryControlRecord(_ object: [String: Any]) -> Bool {
        guard object.count == 2,
              object.keys.allSatisfy({ $0 == "count" || $0 == "finished" }),
              let count = nonNegativeInteger(object["count"]),
              count >= 0,
              finishedMarker(object["finished"])
        else {
            return false
        }
        return true
    }

    /// `log show` can write an acquisition notice into the same unified log that it is
    /// reading. It is not a device/app event and, at small limits, would otherwise crowd
    /// out the very data requested by the caller. Every condition is intentionally exact
    /// so a real log that merely resembles this notice remains observable.
    private func isOwnLogShowAcquisitionEvent(_ object: [String: Any]) -> Bool {
        guard let processImagePath = object["processImagePath"] as? String,
              basename(processImagePath) == "log",
              let subsystem = object["subsystem"] as? String,
              subsystem == "com.apple.log",
              let eventMessage = object["eventMessage"] as? String,
              eventMessage.hasPrefix("log run noninteractively"),
              eventMessage.contains("args: 'log' 'show'")
        else {
            return false
        }
        return true
    }

    private func nonNegativeInteger(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        let double = number.doubleValue
        if double.isFinite,
           double >= 0,
           double.rounded(.towardZero) == double,
           double <= Double(Int.max)
        {
            return Int(double)
        }
        return nil
    }

    private func finishedMarker(_ value: Any?) -> Bool {
        nonNegativeInteger(value) == 1
    }

    private func integer(
        in object: [String: Any],
        keys: [String]
    ) -> Int? {
        for key in keys {
            guard let value = object[key] else { continue }
            if let integer = value as? Int, integer >= 0 {
                return integer
            }
            if let double = value as? Double,
               double.isFinite,
               double >= 0,
               double.rounded(.towardZero) == double,
               double <= Double(Int.max)
            {
                return Int(double)
            }
            if let string = value as? String,
               !string.isEmpty,
               string.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) }),
               let integer = Int(string)
            {
                return integer
            }
        }
        return nil
    }

    private func basename(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = components.last, !last.isEmpty else { return path }
        return String(last)
    }

    private func severity(sourceLevel: String?) -> LogSeverity {
        switch sourceLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "critical", "fatal", "fault", "panic": .critical
        case "error", "err": .error
        case "warning", "warn": .warning
        case "notice": .notice
        case "default", "info", "information": .info
        case "debug", "verbose": .debug
        case "trace": .trace
        case .none, "": .unknown
        default: .unknown
        }
    }

    private func fitsPublicLimits(
        sourceTimestamp: String?,
        sourceLevel: String?,
        message: String,
        tag: String?,
        process: String?,
        subsystem: String?,
        category: String?
    ) -> Bool {
        byteCount(sourceTimestamp) <= LogBackfillLimits.maximumSourceTimestampBytes
            && byteCount(sourceLevel) <= LogBackfillLimits.maximumSourceLevelBytes
            && byteCount(message) <= LogBackfillLimits.maximumMessageBytes
            && byteCount(tag) <= LogBackfillLimits.maximumTagBytes
            && byteCount(process) <= LogBackfillLimits.maximumProcessBytes
            && byteCount(subsystem) <= LogBackfillLimits.maximumSubsystemBytes
            && byteCount(category) <= LogBackfillLimits.maximumCategoryBytes
    }

    private func byteCount(_ value: String?) -> Int {
        value?.lengthOfBytes(using: .utf8) ?? 0
    }

    private func saturatedSum(_ values: Int...) -> Int {
        values.reduce(0) { partial, next in
            guard next > 0 else { return partial }
            return partial > Int.max - next ? Int.max : partial + next
        }
    }
}
