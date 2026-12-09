import Foundation

/// What a person can read and copy about an error besides its sentence: the code, the technical
/// message, the producer's details that are safe to show, the causes and the correlation id.
///
/// One rule for the CLI and the Desktop. Details carry the evidence that explains an error
/// (`cause`, `reason`, `swipes`, `candidateCount`); they also can carry what a person typed or a
/// selector they wrote, so a detail is shown only when its key is not on the sensitive list: the
/// decision is made on the key the producer chose, never on the value.
public struct TrailErrorReport: Hashable, Sendable {
    public struct Line: Hashable, Sendable {
        public let key: String
        public let value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    public let lines: [Line]

    public init(lines: [Line]) {
        self.lines = lines
    }

    /// A daemon error: `code`, `message`, the printable details in the producer's order, `causes`
    /// and `correlationId`. Values are whole (one line each, never cut): this is what a person
    /// copies into a bug report.
    public init(_ error: TrailClientError) {
        var lines = [Line(key: "code", value: error.code.rawValue)]
        let message = Self.compact(error.message, limit: nil)
        if !message.isEmpty { lines.append(Line(key: "message", value: message)) }
        lines += Self.printableDetails(error.details, limit: nil)
        if !error.causes.isEmpty {
            lines.append(Line(key: "causes", value: error.causes.map(\.rawValue).joined(separator: ", ")))
        }
        if !Self.isPlaceholder(correlationID: error.correlationID) {
            lines.append(Line(key: "correlationId", value: error.correlationID))
        }
        self.lines = lines
    }

    /// `client`/`cli` mark errors raised before any request reached the daemon: no log line has them.
    public static func isPlaceholder(correlationID: String) -> Bool {
        ["client", "cli"].contains(correlationID)
    }

    /// The report with more lines after its own (who copies it adds the app and system versions).
    public func appending(_ more: [Line]) -> TrailErrorReport {
        TrailErrorReport(lines: lines + more)
    }

    /// One `key: value` per line: stable and searchable, the same keys the CLI prints.
    public var text: String {
        lines.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }

    // MARK: Detail policy

    /// Keys that carry caller-supplied text, selectors, credentials, or raw process output.
    private static let sensitiveKeys: Set<String> = [
        "pin", "selector", "value", "expectedText", "observedText", "snapshotValue", "character",
        "unsupportedCharacter", "credential", "requestedValue", "rawValue", "header",
        "environment", "rpcMessage", "stderr", "labels", "metadata", "shown", "acceptedValues",
        "detail", "diagnostic", "displayName", "cacheKey",
    ]

    /// A key containing one of these fragments is sensitive whatever its exact spelling.
    private static let sensitiveFragments = [
        "text", "secret", "token", "password", "passcode", "credential", "cookie",
        "authorization", "query", "selector", "typed",
    ]

    public static let maximumDetails = 12
    public static let maximumValueLength = 200

    /// Whether a detail with this key may be shown to a person.
    public static func isPrintable(key: String) -> Bool {
        guard !sensitiveKeys.contains(key) else { return false }
        let lowered = key.lowercased()
        return !sensitiveFragments.contains { lowered.contains($0) }
    }

    /// The printable details, compacted, in the producer's order, at most `maximumDetails`.
    /// `limit` caps each value (the CLI's one-line rendering); `nil` keeps it whole.
    public static func printableDetails(
        _ details: [TrailErrorDetail],
        excluding excluded: Set<String> = [],
        limit: Int? = maximumValueLength
    ) -> [Line] {
        var lines: [Line] = []
        for detail in details where !excluded.contains(detail.key) && isPrintable(key: detail.key) {
            let value = compact(detail.value, limit: limit)
            guard !value.isEmpty else { continue }
            lines.append(Line(key: detail.key, value: value))
            if lines.count == maximumDetails { break }
        }
        return lines
    }

    /// One line, trimmed, at most `limit` characters (`nil`: whole).
    public static func compact(_ value: String, limit: Int? = maximumValueLength) -> String {
        let singleLine = value
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard let limit, singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }
}
