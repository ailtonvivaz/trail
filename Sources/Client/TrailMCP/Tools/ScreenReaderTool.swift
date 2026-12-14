import MCP
import TrailClient

/// The device's real screen reader: `get_screen_reader` reads the state, the cursor,
/// the speech and the app's announcements; `set_screen_reader` turns it on/off (`enabled`) and
/// `perform_screen_reader_action` runs a command of the family (D14) or moves the cursor.
enum ScreenReaderTool {
    fileprivate enum Operation: String, Decodable, Sendable, CaseIterable {
        case status, read, set
        case command = "do"
        case move
        case rate
        case captionPanel
    }

    private struct Arguments: Decodable, Sendable {
        let operation: Operation
        let enabled: Bool?
        let deviceID: String?
        let read: ScreenReaderReadKind?
        let since: UInt64?
        let command: ScreenReaderCommand?
        let elementId: String?
        let x: Double?
        let y: Double?
        let value: Double?

        private enum CodingKeys: String, CodingKey {
            case operation
            case deviceID = "deviceId"
            case enabled, read, since, command, elementId, x, y, value
        }
    }

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_screen_reader",
                    title: "Get screen reader",
                    description: "The device's screen reader (VoiceOver/TalkBack): status (on, which, speech rate in the reader's own scale, caption panel), or read cursor (element under its focus), speech (what it said; phrases of one piece of feedback share a group) or announcements (what the app asked it to say) since a mark; read again from next.",
                    operations: ["status", "read"],
                    outputSchema: TrailMCPToolSplitter.outputBranches(output, [0, 2])
                ),
                .mutating(
                    name: "set_screen_reader",
                    title: "Set screen reader",
                    description: "set turns the device's screen reader on or off with `enabled` (Trail never does it by itself; off restores what Trail changed). rate sets its speech rate (`value` in the reader's scale: VoiceOver percent of its slider 0-100, 50 default; TalkBack multiplier, 1 normal; never restored on off). captionPanel shows or hides the reader's on-screen caption panel with `enabled` (VoiceOver on the iOS Simulator; never restored on off). With the reader on, tap and the other gestures are the reader's: a tap focuses, a double tap activates; scroll still scrolls.",
                    operations: ["set", "rate", "captionPanel"],
                    destructive: false,
                    idempotent: true,
                    outputSchema: TrailMCPToolSplitter.outputBranches(output, [0])
                ),
                .mutating(
                    name: "perform_screen_reader_action",
                    title: "Drive screen reader",
                    description: "Runs one screen reader command (do: next, previous, first, last, activate, longPress, rotorNext, rotorPrevious, rotorDown, rotorUp, scrollUp/Down/Left/Right, escape, magicTap) or moves its cursor (move: elementId or x,y). The reader must be on: see set_screen_reader.",
                    operations: ["do", "move"],
                    destructive: false,
                    idempotent: false,
                    outputSchema: TrailMCPToolSplitter.outputBranches(output, [1])
                ),
            ]
        )
    }

    static func unsplitDefinitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: "screen_reader",
                    title: "Screen reader",
                    description: "Drives and reads the device's screen reader.",
                    inputSchema: input,
                    annotations: nil,
                    outputSchema: output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    let deviceID = try TrailMCPToolSupport.selectedDevice(
                        explicitDeviceID: decoded.deviceID,
                        environmentDeviceID: environmentDeviceID,
                        client: client
                    )
                    switch decoded.operation {
                    case .status, .set:
                        let enabled: Bool? = decoded.operation == .set ? decoded.enabled : nil
                        let result = try await client.screenReaderState(deviceID: deviceID, enabled: enabled)
                        return try TrailMCPResult.success(
                            text: screenReaderStateSummary(result),
                            output: try TrailMCPResult.isoDated(result)
                        )
                    case .rate:
                        guard let value = decoded.value else {
                            throw TrailMCPArgumentError(message: "rate needs value, in the reader's scale (status shows it).")
                        }
                        let result = try await client.setScreenReaderSpeechRate(deviceID: deviceID, value: value)
                        return try TrailMCPResult.success(
                            text: screenReaderStateSummary(result),
                            output: try TrailMCPResult.isoDated(result)
                        )
                    case .captionPanel:
                        guard let shown = decoded.enabled else {
                            throw TrailMCPArgumentError(message: "captionPanel needs enabled: true shows the panel, false hides it.")
                        }
                        let result = try await client.setScreenReaderCaptionPanel(deviceID: deviceID, shown: shown)
                        return try TrailMCPResult.success(
                            text: screenReaderStateSummary(result),
                            output: try TrailMCPResult.isoDated(result)
                        )
                    case .read:
                        guard let read = decoded.read else {
                            throw TrailMCPArgumentError(message: "read needs read: cursor, speech or announcements.")
                        }
                        let result = try await client.readScreenReader(deviceID: deviceID, read, since: decoded.since)
                        return try TrailMCPResult.success(text: screenReaderReadSummary(result), output: try TrailMCPResult.isoDated(result))
                    case .command:
                        guard let command = decoded.command else {
                            throw TrailMCPArgumentError(message: "do needs command.")
                        }
                        let receipt = try await client.performScreenReaderCommand(deviceID: deviceID, command: command)
                        return try TrailMCPResult.success(text: screenReaderReceiptSummary(receipt), output: try TrailMCPResult.isoDated(receipt))
                    case .move:
                        let target: ScreenReaderCursorTarget
                        switch (decoded.elementId, decoded.x, decoded.y) {
                        case let (id?, nil, nil): target = .element(id: id)
                        case let (nil, x?, y?): target = .point(try NormalizedPoint(x: x, y: y))
                        default: throw TrailMCPArgumentError(message: "move needs elementId, or x and y.")
                        }
                        let receipt = try await client.moveScreenReaderCursor(deviceID: deviceID, to: target)
                        return try TrailMCPResult.success(text: screenReaderReceiptSummary(receipt), output: try TrailMCPResult.isoDated(receipt))
                    }
                }
            ),
        ]
    }

    // Branches: 0 state, 1 command receipt, 2 read.
    private static let output: Value = {
        let base: [String: Value] = [
            "deviceId": TrailMCPSchema.string(),
            "sessionId": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ]
        let required = ["deviceId", "sessionId", "generation", "metadata"]
        let frame = TrailMCPSchema.object(
            properties: ["x": TrailMCPSchema.number(), "y": TrailMCPSchema.number(),
                         "width": TrailMCPSchema.number(), "height": TrailMCPSchema.number()],
            required: ["x", "y", "width", "height"]
        )
        let cursor = TrailMCPSchema.object(properties: [
            "elementId": TrailMCPSchema.string(), "frame": frame,
            "label": TrailMCPSchema.string(), "applicationId": TrailMCPSchema.string(),
            "rotor": TrailMCPSchema.string(),
        ])
        let utterance = TrailMCPSchema.object(
            properties: [
                "text": TrailMCPSchema.string(), "timestamp": TrailMCPSchema.string(),
                "mark": TrailMCPSchema.integer(minimum: 0), "group": TrailMCPSchema.string(),
                "interrupted": TrailMCPSchema.boolean(),
                "origin": TrailMCPSchema.string(enum: ScreenReaderUtteranceOrigin.allCases.map(\.rawValue)),
                "startedAt": TrailMCPSchema.string(), "endedAt": TrailMCPSchema.string(),
            ],
            required: ["text", "timestamp", "mark"]
        )
        let announcement = TrailMCPSchema.object(
            properties: [
                "text": TrailMCPSchema.string(), "kind": TrailMCPSchema.string(),
                "priority": TrailMCPSchema.string(), "applicationId": TrailMCPSchema.string(),
                "timestamp": TrailMCPSchema.string(), "mark": TrailMCPSchema.integer(minimum: 0),
            ],
            required: ["text", "kind", "timestamp", "mark"]
        )
        let state = TrailMCPCommonSchemas.screenReaderState
        let speechRate = TrailMCPSchema.object(
            properties: [
                "value": TrailMCPSchema.number(),
                "scale": TrailMCPSchema.string(enum: ScreenReaderSpeechRateScale.allCases.map(\.rawValue)),
                "minimum": TrailMCPSchema.number(), "maximum": TrailMCPSchema.number(),
                "step": TrailMCPSchema.number(), "defaultValue": TrailMCPSchema.number(),
            ],
            required: ["value", "scale", "minimum", "maximum", "step", "defaultValue"]
        )
        return TrailMCPSchema.rootAnyOf([
            TrailMCPSchema.object(
                properties: base.merging([
                    "state": state, "speechRate": speechRate, "captionPanel": TrailMCPSchema.boolean(),
                ]) { _, new in new },
                required: required + ["state"]
            ),
            TrailMCPSchema.object(
                properties: base.merging([
                    "command": TrailMCPSchema.string(enum: ScreenReaderCommand.allCases.map(\.rawValue)),
                    "path": TrailMCPSchema.string(), "cursor": cursor,
                    "utterances": TrailMCPSchema.array(items: utterance),
                    "effect": TrailMCPSchema.string(enum: ScreenReaderCommandEffect.allCases.map(\.rawValue)),
                    "elapsedMs": TrailMCPSchema.number(minimum: 0),
                ]) { _, new in new },
                required: required + ["path", "utterances", "elapsedMs"]
            ),
            TrailMCPSchema.object(
                properties: base.merging([
                    "read": TrailMCPSchema.string(enum: ScreenReaderReadKind.allCases.map(\.rawValue)),
                    "cursor": cursor,
                    "utterances": TrailMCPSchema.array(items: utterance),
                    "announcements": TrailMCPSchema.array(items: announcement),
                    "next": TrailMCPSchema.integer(minimum: 0),
                ]) { _, new in new },
                required: required + ["read"]
            ),
        ])
    }()

    private static let input = TrailMCPSchema.rootOneOf([
        operation(.status),
        operation(
            .read,
            properties: [
                "read": TrailMCPSchema.string(enum: ScreenReaderReadKind.allCases.map(\.rawValue)),
                "since": TrailMCPSchema.integer(minimum: 0),
            ],
            required: ["read"]
        ),
        operation(
            .set,
            properties: ["enabled": TrailMCPSchema.boolean(description: "true turns the screen reader on, false turns it off.")],
            required: ["enabled"]
        ),
        operation(
            .command,
            properties: ["command": TrailMCPSchema.string(enum: ScreenReaderCommand.allCases.map(\.rawValue))],
            required: ["command"]
        ),
        operation(
            .move,
            properties: [
                "elementId": TrailMCPSchema.string(description: "Tree id (e12) or accessibility identifier."),
                "x": TrailMCPSchema.number(minimum: 0, maximum: 1),
                "y": TrailMCPSchema.number(minimum: 0, maximum: 1),
            ]
        ),
        operation(
            .rate,
            properties: ["value": TrailMCPSchema.number()],
            required: ["value"]
        ),
        operation(
            .captionPanel,
            properties: ["enabled": TrailMCPSchema.boolean(description: "true shows the caption panel, false hides it.")],
            required: ["enabled"]
        ),
    ])

    private static func operation(
        _ operation: Operation,
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        TrailMCPSchema.object(
            properties: TrailMCPToolSupport.inputProperties(
                ["operation": TrailMCPSchema.constantString(operation.rawValue)]
                    .merging(properties) { _, replacement in replacement }
            ),
            required: ["operation"] + required
        )
    }

    private static func decode(_ arguments: [String: Value]) throws -> Arguments {
        guard case .string(let raw)? = arguments["operation"], let operation = Operation(rawValue: raw) else {
            throw TrailMCPArgumentError(message: "operation must be status, read, set, rate, captionPanel, do or move.")
        }
        let allowed: Set<String> = switch operation {
        case .status: ["operation", "deviceId"]
        case .set: ["operation", "deviceId", "enabled"]
        case .read: ["operation", "deviceId", "read", "since"]
        case .command: ["operation", "deviceId", "command"]
        case .move: ["operation", "deviceId", "elementId", "x", "y"]
        case .rate: ["operation", "deviceId", "value"]
        case .captionPanel: ["operation", "deviceId", "enabled"]
        }
        return try TrailMCPArgumentDecoder.decode(Arguments.self, from: arguments, allowedKeys: allowed)
    }
}

/// "VoiceOver on, speech rate 50% (0%-100%, default 50%), caption panel off."
private func screenReaderStateSummary(_ result: ScreenReaderStateResult) -> String {
    var text = result.state.summary
    if let rate = result.speechRate {
        text += ", speech rate \(rate.summary) (\(rate.with(rate.minimum).summary)-"
            + "\(rate.with(rate.maximum).summary), default \(rate.with(rate.defaultValue).summary))"
    }
    if let panel = result.captionPanel { text += ", caption panel \(panel ? "on" : "off")" }
    return text + "."
}

private func screenReaderReceiptSummary(_ receipt: ScreenReaderCommandResult) -> String {
    var text = "\(receipt.command?.rawValue ?? "move") via \(receipt.path.rawValue)"
    if let label = receipt.cursor?.label { text += ", cursor: \(label)" }
    if !receipt.utterances.isEmpty {
        text += ", said: " + receipt.utterances.map(\.summaryText).joined(separator: " | ")
    }
    text += "."
    if let warning = receipt.noEffectWarning { text += " Warning: \(warning)" }
    return text
}

private func screenReaderReadSummary(_ result: ScreenReaderReadResult) -> String {
    switch result.read {
    case .cursor: return result.cursor?.label.map { "Cursor on \($0)." } ?? "No element under the reader's focus."
    case .speech: return "\(result.utterances?.count ?? 0) phrases; next \(result.next ?? 0)."
    case .announcements: return "\(result.announcements?.count ?? 0) announcements; next \(result.next ?? 0)."
    }
}
