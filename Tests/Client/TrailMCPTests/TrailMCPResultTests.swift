import Foundation
import MCP
import Testing
import TrailLogging
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP results")
struct TrailMCPResultTests {
    private struct Output: Codable, Equatable {
        let value: String
    }

    private struct SyntheticFailure: Error, CustomStringConvertible {
        let description: String
    }

    @Test("success contains text and structured output")
    func successResult() throws {
        let result = try TrailMCPResult.success(
            text: "Completed.",
            output: Output(value: "ready")
        )

        #expect(result.isError == false)
        #expect(result.structuredContent == .object(["value": "ready"]))
        #expect(result.content == [.text(text: "Completed.", annotations: nil, _meta: nil)])
    }

    @Test("image result carries PNG once outside structured metadata")
    func imageResult() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let result = try TrailMCPResult.image(
            text: "Captured.",
            png: png,
            output: Output(value: "metadata-only")
        )

        #expect(result.structuredContent == .object(["value": "metadata-only"]))
        #expect(
            result.content.contains(
                .image(
                    data: png.base64EncodedString(),
                    mimeType: "image/png",
                    annotations: nil,
                    _meta: nil
                )
            )
        )
    }

    @Test("structured content and media enforce explicit MCP budgets")
    func responseBudgets() throws {
        #expect(throws: TrailMCPResponseLimitError.self) {
            try TrailMCPResult.success(
                text: "Too large.",
                output: Output(
                    value: String(
                        repeating: "x",
                        count: TrailMCPResult.maximumStructuredContentBytes + 1
                    )
                )
            )
        }

        #expect(throws: TrailMCPResponseLimitError.self) {
            try TrailMCPResult.image(
                text: "Too large.",
                png: Data(count: TrailMCPResult.maximumMediaBytes + 1),
                output: Output(value: "metadata")
            )
        }
    }

    @Test("response limit errors remain typed and actionable")
    func responseLimitFailure() throws {
        let result = TrailMCPResult.failure(
            TrailMCPResponseLimitError(kind: .structuredContent, actualBytes: 300_000, maximumBytes: 262_144),
            toolName: "get_logs",
            logger: TrailLogger(.mcp, "tests")
        )
        let wire = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)

        #expect(result.isError == true)
        #expect(wire.contains("response_too_large"))
        #expect(wire.contains("Narrow or page"))
    }

    @Test("Trail errors expose only the safe allow-list")
    func safeTrailError() throws {
        let secret = "bearer-secret-value"
        let message = "Request failed with bearer \(secret) at /private/registry.json."
        let logStore = RecordingLogStore()
        let result = TrailMCPResult.failure(
            TrailClientError(
                code: .deviceNotReady,
                message: message,
                retryable: true,
                correlationID: "correlation-safe",
                details: [.init(key: "token", value: secret)],
                causes: [.runnerUnavailable]
            ),
            toolName: "get_screen",
            logger: recordingLogger(store: logStore)
        )
        let encoded = try JSONEncoder().encode(result)
        let wire = try #require(String(data: encoded, encoding: .utf8))
        let logs = logStore.renderedEntries()

        #expect(result.isError == true)
        #expect(result.structuredContent == nil)
        #expect(!wire.contains(secret))
        #expect(!wire.contains(message))
        #expect(wire.contains("Trail could not complete the tool call."))
        #expect(wire.contains("device_not_ready"))
        #expect(wire.contains("runner_unavailable"))
        // The default payload has no correlationId; the log line always does.
        #expect(!wire.contains("correlation-safe"))
        #expect(!logs.contains(secret))
        #expect(!logs.contains(message))
        #expect(logs.contains("device_not_ready"))
        #expect(logs.contains("correlation-safe"))
    }

    @Test("a failure's text is one line of JSON the agent reads in every client")
    func failureIsJSONLine() throws {
        let result = TrailMCPResult.failure(
            TrailClientError(
                code: .applicationNotForeground,
                message: "raw daemon words",
                retryable: false,
                correlationID: "correlation-json",
                details: [
                    .init(key: "presence", value: "background"),
                    .init(key: "applicationId", value: "com.example"),
                    .init(key: "path", value: "/private/secret"),
                    .init(key: "nativeError", value: "NSPOSIXErrorDomain 2"),
                    .init(key: "field", value: "a"),
                    .init(key: "field", value: "b"),
                    .init(key: "field", value: "a"),
                ]
            ),
            toolName: "snapshot",
            logger: TrailLogger(.mcp, "tests")
        )
        guard case let .text(text, _, _)? = result.content.first else {
            Issue.record("missing text")
            return
        }
        #expect(!text.contains("\n"))
        #expect(!text.contains("/private/secret"))
        #expect(!text.contains("NSPOSIXErrorDomain"))
        #expect(!text.contains("raw daemon words"))
        let payload = try errorPayload(result)
        #expect(payload.code == "application_not_foreground")
        #expect(payload.causes.isEmpty)
        #expect(!text.contains("correlationId"))
        #expect(!text.contains("causes"))
        #expect(payload.details == ["presence": "background", "applicationId": "com.example", "field": "a, b"])
        #expect(payload.userDecision == nil)
    }

    @Test("what the user decided rides inside the failure's JSON")
    func failureCarriesUserDecision() throws {
        let failure = TrailMCPResult.failure(
            TrailMCPArgumentError(message: "Bad."),
            toolName: "delete_capture",
            logger: TrailLogger(.mcp, "tests")
        )
        let noted = TrailMCPResult.noting(userDecision: "The user confirmed.", inError: failure)
        let payload = try errorPayload(noted)
        #expect(noted.isError == true)
        #expect(noted.structuredContent == nil)
        #expect(payload.code == "invalid_argument")
        #expect(payload.message == "Bad.")
        #expect(payload.userDecision == "The user confirmed.")
    }

    @Test("a success's text is a single bounded summary line")
    func summaryIsOneBoundedLine() throws {
        let multiline = try TrailMCPResult.success(text: "first\nsecond", output: Output(value: "v"))
        #expect(multiline.content == [.text(text: "first second", annotations: nil, _meta: nil)])

        let long = try TrailMCPResult.success(
            text: String(repeating: "é", count: TrailMCPResult.maximumSummaryBytes),
            output: Output(value: "v")
        )
        guard case let .text(text, _, _)? = long.content.first else {
            Issue.record("missing text")
            return
        }
        #expect(text.utf8.count <= TrailMCPResult.maximumSummaryBytes)
        #expect(text.hasSuffix("…"))
        #expect(long.structuredContent == .object(["value": "v"]))
    }

    @Test("unknown errors are generic and redact their description")
    func redactsUnknownError() throws {
        let secret = "private/path/token"
        let result = TrailMCPResult.failure(
            SyntheticFailure(description: secret),
            toolName: "list_devices",
            logger: TrailLogger(.mcp, "tests")
        )
        let encoded = try JSONEncoder().encode(result)
        let wire = try #require(String(data: encoded, encoding: .utf8))

        #expect(result.structuredContent == nil)
        #expect(!wire.contains(secret))
        #expect(wire.contains("internal"))
        #expect(wire.contains("Trail could not complete the tool call."))
    }
}

/// The payload of a failed result, decoded from its one-line JSON text.
func errorPayload(_ result: CallTool.Result) throws -> TrailMCPErrorPayload {
    guard result.isError == true, case let .text(text, _, _)? = result.content.first else {
        throw TrailMCPErrorPayloadMissing()
    }
    return try JSONDecoder().decode(TrailMCPErrorPayload.self, from: Data(text.utf8))
}

struct TrailMCPErrorPayloadMissing: Error {}

/// Keeps what one logger wrote. Destinations are process-wide and tests run together, so the
/// store only takes the lines of its own category.
private final class RecordingLogStore: TrailLogSink, @unchecked Sendable {
    let logger = TrailLogger(.mcp, "tests.result-log")
    private let lock = NSLock()
    private var entries: [String] = []

    func write(_ entry: TrailLogEntry) {
        guard entry.category == logger.category else { return }
        lock.withLock {
            entries.append("\(entry.level.name) \(entry.message)")
        }
    }

    func renderedEntries() -> String {
        lock.withLock {
            entries.joined(separator: "\n")
        }
    }
}

private func recordingLogger(store: RecordingLogStore) -> TrailLogger {
    TrailLog.add(TrailLogDestination(store, from: .debug))
    return store.logger
}

@Suite("TrailMCP agent guidance")
struct TrailMCPAgentGuidanceTests {
    @Test("errors an agent hit while driving the sample say what to do next", arguments: [
        (TrailClientErrorCode.inputUnsupported, "back button"),
        (TrailClientErrorCode.targetNotActionable, "scroll it into view"),
        (TrailClientErrorCode.deviceNotReady, "start_device"),
        (TrailClientErrorCode.deviceAmbiguous, "deviceId"),
    ])
    func guidance(code: TrailClientErrorCode, hint: String) {
        let guidance = TrailMCPResult.agentGuidance(for: TrailClientError(code: code, message: "raw"))
        #expect(guidance?.contains(hint) == true)
    }

    @Test("the loop's errors reach the agent with their own next step", arguments: [
        (TrailClientErrorCode.targetNotFound, "snapshot"),
        (TrailClientErrorCode.targetAmbiguous, "role or an index"),
        (TrailClientErrorCode.runnerUnavailable, "list_devices"),
        (TrailClientErrorCode.timeout, "retry this tool"),
        (TrailClientErrorCode.actionOutcomeUnknown, "before repeating"),
        (TrailClientErrorCode.daemonUnavailable, "Trail app"),
    ])
    func loopGuidance(code: TrailClientErrorCode, hint: String) {
        let guidance = TrailMCPResult.agentGuidance(for: TrailClientError(code: code, message: "raw"))
        #expect(guidance?.contains(hint) == true)
        #expect((guidance?.utf8.count ?? 999) <= 300)
    }

    @Test("the app in front crosses the MCP boundary and the message names it")
    func foregroundApplicationCrosses() throws {
        let result = TrailMCPResult.failure(
            TrailClientError(
                code: .applicationNotForeground,
                message: "raw daemon words",
                retryable: true,
                correlationID: "c",
                details: [
                    .init(key: "foregroundApplicationId", value: "com.other.app"),
                    .init(key: "observed", value: "com.other.app"),
                ]
            ),
            toolName: "tap",
            logger: TrailLogger(.mcp, "tests")
        )
        let payload = try errorPayload(result)
        #expect(payload.details == ["foregroundApplicationId": "com.other.app"])
        #expect(payload.message.contains("com.other.app is in front"))
    }

    @Test("a known cause keeps the generic answer")
    func withCause() {
        let error = TrailClientError(code: .targetNotActionable, message: "raw", causes: [.runnerUnavailable])
        #expect(TrailMCPResult.agentGuidance(for: error) == nil)
    }

    /// The table moved to `TrailClientErrorGuidance`; the agent must read exactly what it read
    /// before the move.
    @Test("the shared table gives the agent the same words as before it moved to the client")
    func sameWordsAsBefore() {
        func guidance(_ code: TrailClientErrorCode, reason: String? = nil) -> String? {
            TrailMCPResult.agentGuidance(for: TrailClientError(
                code: code,
                message: "raw",
                details: reason.map { [.init(key: "reason", value: $0)] } ?? []
            ))
        }
        #expect(guidance(.deviceNotReady) == "The device is not running or not ready yet. list_devices "
            + "shows its state: start a stopped one with start_device; if it is starting, "
            + "retry in a few seconds.")
        #expect(guidance(.inputUnsupported) == "This device does not take that input. iOS has no "
            + "physical back: tap the app's own back button (often accessibilityIdentifier BackButton) "
            + "or swipe from the left edge. list_capabilities lists what each device supports.")
        #expect(guidance(.targetNotActionable) == "The element is there but cannot take the action now: "
            + "it may be disabled, off screen, or covered (a tab bar, a keyboard, an overlay). Read the "
            + "frame in snapshot, scroll it into view or dismiss what covers it, then retry.")
        #expect(guidance(.deviceAmbiguous) == "More than one device is running and this call named none. "
            + "List them with list_devices, ask the user which one if it is not clear, and call again "
            + "with its deviceId.")
        #expect(guidance(.deviceNotReady, reason: "device_locked") == "The device is locked: its lock "
            + "screen is showing. Take a screenshot to see it. Ask the user to unlock it, or ask for the "
            + "PIN and enter it with tap or type_text (tap the field or keys, type the digits, press return). "
            + "Screenshots, the screen stream and input work while locked; retry this tool once it is "
            + "unlocked. More in skill://trail/references/recovery.md.")
        #expect(guidance(.deviceNotReady, reason: "device_unlocking") == "The device was just unlocked "
            + "and Trail is still preparing it. Retry this tool in a few seconds.")
    }
}
