import Foundation
import TrailLogging
import MCP
import TrailClient

/// A failed call as the agent reads it (never the `correlationId`: the log line always has it). Claude Code hands the model only the text of an
/// `isError` result, so the
/// text is this payload as one line of JSON; there is no `structuredContent` (it would not
/// match the tool's `outputSchema`, and Codex would read it twice).
struct TrailMCPErrorPayload: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let retryable: Bool
    /// Encoded only when non-empty.
    let causes: [String]
    /// The failure's details an agent can act on (`presence`, `reason`, `field`, `supported`…),
    /// only keys in `TrailMCPResult.agentDetailKeys`; absent when there is none.
    var details: [String: String]? = nil
    /// What the user decided in the client before the call failed.
    var userDecision: String? = nil

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case retryable
        case causes
        case details
        case userDecision
    }
}

extension TrailMCPErrorPayload {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            code: try container.decode(String.self, forKey: .code),
            message: try container.decode(String.self, forKey: .message),
            retryable: try container.decode(Bool.self, forKey: .retryable),
            causes: try container.decodeIfPresent([String].self, forKey: .causes) ?? [],
            details: try container.decodeIfPresent([String: String].self, forKey: .details),
            userDecision: try container.decodeIfPresent(String.self, forKey: .userDecision)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(code, forKey: .code)
        try container.encode(message, forKey: .message)
        try container.encode(retryable, forKey: .retryable)
        if !causes.isEmpty { try container.encode(causes, forKey: .causes) }
        try container.encodeIfPresent(details, forKey: .details)
        try container.encodeIfPresent(userDecision, forKey: .userDecision)
    }
}

struct TrailMCPResponseLimitError: Error, Equatable, Sendable {
    enum Kind: String, Sendable {
        case structuredContent = "structured_content"
        case media
    }

    let kind: Kind
    let actualBytes: Int
    let maximumBytes: Int
}

enum TrailMCPResult {
    private static let publicOperationFailureMessage = "Trail could not complete the tool call."
    /// The text of a successful result is a one-line summary: Claude Code never shows it to the
    /// model (only `structuredContent`) and Codex reads it next to the structure, so everything
    /// the agent needs lives in the structure. A longer summary is cut, never refused.
    static let maximumSummaryBytes = 512
    static let maximumStructuredContentBytes = 256 * 1_024
    static let maximumMediaBytes = 8 * 1_024 * 1_024

    /// A result model as structured content with its dates as ISO 8601 strings, the way the CLI
    /// prints them and the output schemas declare them (a bare `Date` encodes as a number).
    static func isoDated<Output: Encodable>(_ output: Output) throws -> Value {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(Value.self, from: encoder.encode(output))
    }

    static func success<Output: Codable>(
        text: String,
        output: Output,
        additionalContent: [Tool.Content] = []
    ) throws -> CallTool.Result {
        let structuredBytes = try JSONEncoder().encode(output).count
        guard structuredBytes <= maximumStructuredContentBytes else {
            throw TrailMCPResponseLimitError(
                kind: .structuredContent,
                actualBytes: structuredBytes,
                maximumBytes: maximumStructuredContentBytes
            )
        }
        return try CallTool.Result(
            content: [.text(text: summaryLine(text), annotations: nil, _meta: nil)] + additionalContent,
            structuredContent: output,
            isError: false
        )
    }

    static func image<Output: Codable>(
        text: String,
        png: Data,
        output: Output,
        additionalContent: [Tool.Content] = []
    ) throws -> CallTool.Result {
        try image(
            text: text,
            data: png,
            mimeType: "image/png",
            output: output,
            additionalContent: additionalContent
        )
    }

    static func image<Output: Codable>(
        text: String,
        data: Data,
        mimeType: String,
        output: Output,
        additionalContent: [Tool.Content] = []
    ) throws -> CallTool.Result {
        guard data.count <= maximumMediaBytes else {
            throw TrailMCPResponseLimitError(
                kind: .media,
                actualBytes: data.count,
                maximumBytes: maximumMediaBytes
            )
        }
        return try success(
            text: text,
            output: output,
            additionalContent: [
                .image(
                    data: data.base64EncodedString(),
                    mimeType: mimeType,
                    annotations: nil,
                    _meta: nil
                )
            ] + additionalContent
        )
    }

    static func failure(
        _ error: Error,
        toolName: String,
        logger: TrailLogger
    ) -> CallTool.Result {
        let payload: TrailMCPErrorPayload
        switch error {
        case let error as TrailMCPResponseLimitError:
            logger.debug(
                "Trail MCP response exceeded its protocol budget",
                [
                    "tool": .private(toolName),
                    "kind": .private(error.kind),
                    "actual.bytes": .public(error.actualBytes),
                    "maximum.bytes": .public(error.maximumBytes),
                ]
            )
            payload = TrailMCPErrorPayload(
                code: "response_too_large",
                message: "Trail produced more evidence than this MCP response allows. Narrow or page the request.",
                retryable: true,
                causes: []
            )
        case let error as TrailClientError:
            logger.debug(
                "Trail client operation failed",
                [
                    "tool": .private(toolName),
                    "error.code": .public(error.code),
                    "cid": .id(error.correlationID),
                ]
            )
            payload = TrailMCPErrorPayload(
                code: error.code.rawValue,
                message: agentGuidance(for: error) ?? publicOperationFailureMessage,
                retryable: error.retryable,
                causes: error.causes.map(\.rawValue),
                details: agentDetails(error.details)
            )
        case let error as TrailMCPArgumentError:
            logger.debug(
                "Trail MCP rejected tool arguments",
                ["tool": .private(toolName)]
            )
            payload = TrailMCPErrorPayload(
                code: TrailClientErrorCode.invalidArgument.rawValue,
                message: error.message,
                retryable: false,
                causes: []
            )
        case is CancellationError:
            logger.debug(
                "Trail MCP tool call was cancelled",
                ["tool": .private(toolName)]
            )
            payload = TrailMCPErrorPayload(
                code: TrailClientErrorCode.cancelled.rawValue,
                message: "Trail tool call was cancelled.",
                retryable: false,
                causes: []
            )
        default:
            logger.debug(
                "Unexpected Trail MCP tool failure",
                [
                    "tool": .private(toolName),
                    "error.type": .type(of: error),
                ]
            )
            payload = TrailMCPErrorPayload(
                code: TrailClientErrorCode.internal.rawValue,
                message: publicOperationFailureMessage,
                retryable: false,
                causes: []
            )
        }
        return errorResult(payload)
    }

    /// Trail-owned guidance for a failure an agent can act on. The table lives in
    /// `TrailClientErrorGuidance`, shared with the CLI; the daemon's own message never crosses
    /// the MCP boundary.
    static func agentGuidance(for error: TrailClientError) -> String? {
        error.guidance(for: .mcp)
    }

    /// Detail keys that cross the MCP boundary: what an agent acts on, never a path, a native
    /// error, an executable, a free-text cause or a value the user typed.
    static let agentDetailKeys: Set<String> = [
        "presence", "reason", "field", "operation", "capability", "requested", "supported",
        "applicationId", "bundleId", "deviceId", "sessionId", "generation", "snapshotId",
        "actionId", "elementId", "captureId", "exportId", "trafficId", "candidateCount", "count", "minimum",
        "maximum", "maximumBytes", "bytes", "kind", "status", "phase", "feature", "setting",
        "orientation", "scope",
        // application_not_foreground: the app the daemon saw in front (a bundle or package id),
        // so the message can name it. Absent when no app was observed in front.
        "foregroundApplicationId",
        // A Wi-Fi connection or pairing that failed: the stable diagnostic code, never a secret.
        "diagnostic",
        // A scroll's failure: how far it went, which way, in what, and the target's last state.
        "swipes", "direction", "containerId", "state",
        // A batch refused before it ran: which step (from 1), tool and variable.
        "step", "tool", "variable",
    ]

    static func agentDetails(_ details: [TrailErrorDetail]) -> [String: String]? {
        var allowed: [String: [String]] = [:]
        for detail in details where agentDetailKeys.contains(detail.key) {
            if detail.key == "exportId", UUID(uuidString: detail.value) == nil { continue }
            if allowed[detail.key]?.contains(detail.value) != true {
                allowed[detail.key, default: []].append(detail.value)
            }
        }
        return allowed.isEmpty ? nil : allowed.mapValues { $0.joined(separator: ", ") }
    }

    /// The summary as one line within `maximumSummaryBytes`.
    static func summaryLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard line.utf8.count > maximumSummaryBytes else { return line }
        var cut = ""
        for character in line {
            if cut.utf8.count + character.utf8.count + 3 > maximumSummaryBytes { break }
            cut.append(character)
        }
        return cut + "…"
    }

    static func errorResult(_ payload: TrailMCPErrorPayload) -> CallTool.Result {
        CallTool.Result(
            content: [.text(text: errorText(payload), annotations: nil, _meta: nil)],
            structuredContent: nil,
            isError: true
        )
    }

    static func errorText(_ payload: TrailMCPErrorPayload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload) else {
            return #"{"code":"internal","message":"Trail could not complete the tool call.","retryable":false}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The same failure with what the user decided, read back from the result's JSON text.
    static func noting(userDecision note: String, inError result: CallTool.Result) -> CallTool.Result {
        guard case let .text(text, _, _)? = result.content.first,
              var payload = try? JSONDecoder().decode(TrailMCPErrorPayload.self, from: Data(text.utf8))
        else { return result }
        payload.userDecision = note
        return errorResult(payload)
    }
}
