import Foundation
import TrailLogging
import MCP
import TrailClient

/// What Trail asks the person at the agent before or during a call: confirming an action that cannot
/// be undone or that reaches beyond the test device, and choosing the device when more than one is
/// running and the call named none. What stays in the test device and can be undone never asks.
///
/// With a client that declared `elicitation`, the question goes to the person through it
/// (`elicitation/create`). It never holds a test for long: without an answer within the limit nothing
/// runs and the agent goes on with the rest (`confirmation_unanswered`). Without `elicitation`, such a
/// tool answers `confirmation_required` and runs only when called again with `confirm: true`; an
/// ambiguous device stays the daemon's `device_ambiguous` error, which says how to name one.
struct TrailMCPHumanInput: Sendable {
    /// The tools whose every operation erases something that does not come back.
    static let confirmedTools: Set<String> = [
        "delete_capture",
        "delete_microphone_preset",
        "forget_device",
        "delete_device",
        "restart_adb_server",
        "set_command_link",
        "release_device",
        "take_over_device",
        "release_device_control",
        "enable_remote_access",
        "invite_network_sharing_device",
    ]

    /// Tools in `confirmedTools` whose effect is disruptive but not irreversible: the refusal says
    /// what happens instead of "cannot be undone".
    static let reversibleConfirmedTools: Set<String> = [
        "restart_adb_server", "set_command_link", "release_device", "take_over_device",
        "release_device_control", "enable_remote_access", "invite_network_sharing_device",
    ]

    /// A tool that confirms only some of its calls: those whose `argument` has one of `values`.
    struct ConfirmedCalls: Sendable {
        let argument: String
        let values: Set<String>
    }

    /// Disruptive, not irreversible.
    static let confirmedCalls: [String: ConfirmedCalls] = [
        "pair_remote_client": .init(argument: "operation", values: ["open_link", "allow"]),
        "set_network_sharing": .init(argument: "operation", values: ["enable", "add_domain"]),
    ]

    /// Whether this call needs the person's yes before it runs.
    static func requiresConfirmation(toolName: String, arguments: [String: Value]) -> Bool {
        if confirmedTools.contains(toolName) { return true }
        guard let calls = confirmedCalls[toolName], let value = arguments[calls.argument]?.stringValue
        else { return false }
        return calls.values.contains(value)
    }

    /// The daemon decides which calls need confirmation, per call or per Session. `erase_app`,
    /// `run_scenario` and `run_batch` need it only to erase app data on a physical device.
    static let daemonConfirmedTools: Set<String> = [
        "erase_app",
        "run_scenario",
        "run_batch",
        "set_location",
        "delete_location_place",
        "control_location_trip",
        "set_clipboard",
        "set_accessibility_settings",
        "restart_accessibility_service",
        "set_screen_reader",
        "perform_screen_reader_action",
    ]

    /// Tools that declare `confirm: true` themselves and refuse without it on their own (the answer
    /// says confirmation is required): no server elicitation, no physical-device guidance text.
    static let selfConfirmedTools: Set<String> = ["start_platform_setup"]

    /// Every tool whose schema lists `confirm`.
    static let confirmArgumentTools: Set<String> = confirmedTools.union(daemonConfirmedTools)
        .union(selfConfirmedTools).union(confirmedCalls.keys)

    static let daemonConfirmationGuidance =
        " On a physical device Trail may ask the person first; pass confirm: true only if they already agreed."

    /// Under the field of every question, so a person who comes back late knows what happened.
    static let limitNote =
        "Without an answer in \(TrailMCPServer.defaultQuestionLimit.components.seconds / 60) minutes, nothing runs."

    static let confirmArgument = "confirm"
    static let confirmationRequiredCode = "confirmation_required"
    static let confirmationDeclinedCode = "confirmation_declined"
    /// Nobody answered in time, or the person closed the question without choosing.
    static let confirmationUnansweredCode = "confirmation_unanswered"

    /// Whether the connected client takes elicitation requests; set once from `initialize`.
    actor ClientSupport {
        private(set) var supportsElicitation = false

        func record(_ capabilities: Client.Capabilities) {
            supportsElicitation = capabilities.elicitation != nil
        }
    }

    enum Gate: Sendable {
        /// Run with these arguments; `note` says what the user decided, for the agent to read.
        case proceed([String: Value], note: String? = nil)
        case answer(CallTool.Result)
    }

    let questions: TrailMCPQuestionTransport
    let support: ClientSupport
    let client: (any TrailMCPClient)?
    let logger: TrailLogger

    // MARK: Confirmation

    /// Lets an irreversible call through only once the person confirmed it; strips `confirm`.
    func confirm(tool: Tool, arguments: [String: Value]) async throws -> Gate {
        guard Self.requiresConfirmation(toolName: tool.name, arguments: arguments) else {
            return .proceed(arguments)
        }
        var arguments = arguments
        let confirmed = arguments.removeValue(forKey: Self.confirmArgument)
        if confirmed == .bool(true) { return .proceed(arguments) }

        let summary = await currentSummary(tool: tool, arguments: arguments)
            ?? Self.summary(tool: tool, arguments: arguments)
        guard await support.supportsElicitation else {
            return .answer(Self.refusal(
                code: Self.confirmationRequiredCode,
                message: "\(summary).\(Self.irreversibleClause(for: tool)) Do what does not need it, then ask the "
                    + "user to confirm it and call \(tool.name) again with the same arguments and confirm: true."
            ))
        }
        let answer = try await askForYes(
            tool: tool,
            message: Self.isReversible(tool)
                ? summary
                : "\(summary).\(Self.irreversibleClause(for: tool))"
        )
        if answer == .yes {
            return .proceed(arguments, note: "The user confirmed this in the client: \(summary).")
        }
        return .answer(Self.refusal(answer, summary: summary))
    }

    private enum Answer: String, CaseIterable {
        case yes, no
        /// Nobody answered in time, or the person closed the question without choosing.
        case unanswered
    }

    /// Asks the person for a yes, with a form of one checkbox.
    private func askForYes(tool: Tool, message: String) async throws -> Answer {
        let result = try await questions.ask(.init(
            message: message,
            requestedSchema: .init(
                title: tool.title ?? tool.annotations.title ?? tool.name,
                properties: [
                    Self.confirmArgument: .object([
                        "type": .string("boolean"),
                        "title": .string("Yes, do it"),
                        "description": .string(Self.limitNote),
                        "default": .bool(false),
                    ]),
                ],
                required: [Self.confirmArgument]
            )
        ))
        let answer: Answer = switch result?.action {
        case nil, .cancel: .unanswered
        case .accept where result?.content?[Self.confirmArgument] == .bool(true): .yes
        case .accept, .decline: .no
        }
        logger.debug(
            "The person was asked to confirm a Trail tool",
            ["tool": .private(tool.name), "answer": .public(answer)]
        )
        return answer
    }

    /// What the agent reads when there was no yes. After a refusal it stops trying; without an answer it
    /// goes on, because the person may simply not be there.
    private static func refusal(_ answer: Answer, summary: String) -> CallTool.Result {
        guard answer == .unanswered else {
            return refusal(
                code: confirmationDeclinedCode,
                message: "The user did not confirm: \(summary). Nothing was changed; do not retry "
                    + "unless the user asks again."
            )
        }
        return refusal(
            code: confirmationUnansweredCode,
            message: "The user did not answer: \(summary). Nothing was changed. Go on with what does not "
                + "need it and tell the user at the end what is left; try again only if they reply."
        )
    }

    /// The summary of a call that opens something its arguments do not name: the device that waits, the
    /// domains that are shared. Nil for any other call, and when the daemon cannot say.
    private func currentSummary(tool: Tool, arguments: [String: Value]) async -> String? {
        switch tool.name {
        case "pair_remote_client": await waitingDeviceSummary(arguments: arguments)
        case "set_network_sharing", "invite_network_sharing_device":
            await sharedDomainsSummary(tool: tool, arguments: arguments)
        default: nil
        }
    }

    /// What turning network sharing on, or letting one more device in, opens: the domains saved now.
    private func sharedDomainsSummary(tool: Tool, arguments: [String: Value]) async -> String? {
        guard arguments["domain"] == nil, let client else { return nil }
        do {
            let domains = try await client.networkSharing().domains
            guard !domains.isEmpty else { return nil }
            return Self.summary(tool: tool, arguments: arguments, sharedDomains: domains.joined(separator: ", "))
        } catch {
            logger.debug("The shared domains could not be read", ["error": .error(error)])
            return nil
        }
    }

    /// What letting a waiting device in does, naming that device, so the person knows which one
    /// they allow. The code is the one the call carries: the daemon's own never reaches the agent.
    /// Nil for any other operation and for a request that is not waiting.
    private func waitingDeviceSummary(arguments: [String: Value]) async -> String? {
        guard arguments["operation"]?.stringValue == "allow",
            let requestID = arguments["requestId"]?.stringValue, let client
        else { return nil }
        let status: TrailRemoteAccessStatus
        do {
            status = try await client.performRemoteAccess(.status)
        } catch {
            logger.debug("The waiting device could not be read", ["error": .private("\(error)")])
            return nil
        }
        guard let request = status.pendingRequests.first(where: { $0.requestID == requestID }) else { return nil }
        let origin = request.origin.map { ", from \(Self.toldByDevice($0))" } ?? ""
        let code = arguments["code"]?.stringValue.map { ", code \(Self.toldByDevice($0))" } ?? ""
        return "Let the device that calls itself \"\(Self.toldByDevice(request.deviceName))\" "
            + "(\(Self.toldByDevice(request.deviceModel))\(origin)\(code)) use the devices of this Mac"
    }

    /// Text a device chose for itself, as a question can carry it: one short line, without the
    /// characters that hide or reorder what is around them.
    static func toldByDevice(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: scalar != "\""
            }
        }
        return String(String.UnicodeScalarView(kept.prefix(64)))
    }

    enum DaemonConfirmation: Sendable {
        /// The person said yes: call again with these arguments (`confirm: true`).
        case confirmed([String: Value], note: String)
        /// The person said no, or nobody answered.
        case refused(CallTool.Result)
    }

    /// The daemon answered `confirmation_required` (an effect on the device that Trail asks
    /// the person for, once per Session or every call). Asks through elicitation with the
    /// daemon's own `summary` and, on yes, gives the arguments to call again with `confirm: true`.
    /// Nil when the client cannot ask: the caller then returns the daemon's refusal, whose
    /// message and details already say what to confirm.
    func confirmDaemonRefusal(
        tool: Tool,
        error: TrailClientError,
        arguments: [String: Value]
    ) async throws -> DaemonConfirmation? {
        guard await support.supportsElicitation else { return nil }
        let question = error.details.first { $0.key == "summary" }?.value ?? error.message
        // The daemon's summaries are sentences; the texts below add their own period.
        let summary = question.hasSuffix(".") ? String(question.dropLast()) : question
        let everyCall = error.details.first { $0.key == "scope" }?.value == "everyCall"
        let answer = try await askForYes(tool: tool, message: question)
        if answer == .yes {
            var confirmed = arguments
            confirmed[Self.confirmArgument] = .bool(true)
            let scope = everyCall ? "" : " It holds until this Session ends."
            return .confirmed(
                confirmed,
                note: "The user confirmed this in the client: \(summary).\(scope)"
            )
        }
        return .refused(Self.refusal(answer, summary: summary))
    }

    private static func irreversibleClause(for tool: Tool) -> String {
        isReversible(tool) ? "" : " This cannot be undone."
    }

    private static func isReversible(_ tool: Tool) -> Bool {
        reversibleConfirmedTools.contains(tool.name) || confirmedCalls[tool.name] != nil
    }

    /// What an irreversible call is about to do, in the words the person sees.
    static func summary(
        tool: Tool,
        arguments: [String: Value],
        sharedDomains: String = "the shared domains"
    ) -> String {
        switch tool.name {
        case "delete_microphone_preset":
            let preset = arguments["presetId"]?.stringValue ?? "the selected preset"
            let app = arguments["applicationId"]?.stringValue ?? "the selected app"
            return "Delete microphone preset \(preset) for \(app)"
        case "delete_capture":
            let ids = arguments["captureIds"]?.arrayValue?.compactMap(\.stringValue)
                ?? arguments["captureId"]?.stringValue.map { [$0] } ?? []
            return ids.count == 1
                ? "Delete Capture \(ids[0]) from the gallery"
                : "Delete \(ids.count) Captures from the gallery"
        case "take_over_device":
            let target = arguments["deviceId"]?.stringValue ?? "the device"
            return "Take \(target) over from another Trail on this Mac: that Trail's Session on it ends"
        case "release_device_control":
            let target = arguments["deviceId"]?.stringValue ?? "the device"
            return "Release the active agent's exclusive control on \(target)"
        case "release_device":
            let target = arguments["deviceId"]?.stringValue ?? "the device"
            return "Stop using \(target): every other client of it (agents, CLI) is interrupted"
        case "forget_device":
            return "Forget \(arguments["deviceId"]?.stringValue ?? "the device"): Trail stops listing it until it is connected again"
        case "delete_device":
            return "Delete \(arguments["deviceId"]?.stringValue ?? "the device"): it is turned off if it is on and removed with its apps and data"
        case "enable_remote_access":
            return "Let paired iPhones and iPads use the devices of this Mac over the local network"
        case "pair_remote_client":
            guard let request = arguments["requestId"]?.stringValue else {
                return "Make a one-time link that pairs an iPhone or iPad with this Mac"
            }
            return "Let the device of request \(request) use the devices of this Mac"
        case "invite_network_sharing_device":
            return "Make a one-time link that lets a device open \(sharedDomains) through this Mac's network and VPN"
        case "set_network_sharing":
            let domains = arguments["domain"]?.stringValue ?? sharedDomains
            return "Let added devices open \(domains) through this Mac's network and VPN"
        case "restart_adb_server":
            return "Restart the adb server. \(ADBServerRestartNotice.warning)"
        case "set_command_link":
            switch arguments["operation"]?.stringValue {
            case "remove": return "Remove the `trail` command link from the terminal folder"
            case "replace": return "Point the terminal `trail` command to this Trail, replacing the link to another Trail"
            default: return "Link this Trail as the terminal `trail` command"
            }
        default:
            return tool.title ?? tool.annotations.title ?? tool.name
        }
    }

    /// The schema of a confirmed tool, with `confirm` added wherever it lists properties.
    static func addingConfirm(to schema: Value) -> Value {
        guard case .object(var root) = schema else { return schema }
        if case .object(var properties)? = root["properties"] {
            properties[confirmArgument] = .object([
                "type": .string("boolean"),
                "description": .string(
                    "true only after the user confirmed this; without it the call asks the user "
                        + "or answers confirmation_required."
                ),
            ])
            root["properties"] = .object(properties)
        }
        for combinator in ["oneOf", "anyOf"] {
            if case .array(let branches)? = root[combinator] {
                root[combinator] = .array(branches.map(addingConfirm(to:)))
            }
        }
        return .object(root)
    }

    /// Where the result says what the user decided: Claude Code shows the model the structured
    /// result, not the text, so the decision rides in an optional `userDecision` field.
    static let userDecisionKey = "userDecision"

    static func addingUserDecision(to schema: Value?) -> Value? {
        guard let schema, case .object(var root) = schema else { return schema }
        if case .object(var properties)? = root["properties"] {
            properties[userDecisionKey] = .object([
                "type": .string("string"),
                "description": .string("What the user decided in the client."),
            ])
            root["properties"] = .object(properties)
        }
        for combinator in ["oneOf", "anyOf"] {
            if case .array(let branches)? = root[combinator] {
                root[combinator] = .array(branches.map { addingUserDecision(to: $0) ?? $0 })
            }
        }
        return .object(root)
    }

    // MARK: Device choice

    /// The device the user picked: the arguments to call again with, and how the picker named it.
    struct DeviceChoice {
        var arguments: [String: Value]
        var deviceID: String
        var label: String

        /// What the agent reads: the device as the user saw it, and the id to pass next time.
        var note: String {
            "The user chose \(label) in the client; pass deviceId \"\(deviceID)\" next time."
        }
    }

    static func label(_ device: DeviceDescriptor) -> String {
        "\(device.name) (\(device.platform.rawValue) \(device.environment.rawValue), \(device.reference))"
    }

    /// After `device_ambiguous` on a call that named no device: asks which device and gives the
    /// arguments to call again with, or nil when nothing can be asked or nobody chose one.
    func chooseDevice(tool: Tool, arguments: [String: Value]) async throws -> DeviceChoice? {
        guard await support.supportsElicitation, let client, arguments["deviceId"] == nil,
              Self.acceptsDeviceID(tool.inputSchema)
        else { return nil }
        let started = try await client.devices().devices.filter { $0.observedState == .started }
        guard started.count > 1 else { return nil }
        let answer = try await questions.ask(.init(
            message: "More than one device is running. Which one should Trail use for "
                + "\(tool.title ?? tool.annotations.title ?? tool.name)?",
            requestedSchema: .init(
                properties: [
                    "deviceId": .object([
                        "type": .string("string"),
                        "title": .string("Device"),
                        "description": .string(Self.limitNote),
                        "oneOf": .array(started.map { device in
                            .object([
                                "const": .string(device.deviceID),
                                "title": .string(Self.label(device)),
                            ])
                        }),
                    ]),
                ],
                required: ["deviceId"]
            )
        ))
        guard let answer, answer.action == .accept,
              let deviceID = answer.content?["deviceId"]?.stringValue,
              let device = started.first(where: { $0.deviceID == deviceID })
        else { return nil }
        var arguments = arguments
        arguments["deviceId"] = .string(deviceID)
        return DeviceChoice(arguments: arguments, deviceID: deviceID, label: Self.label(device))
    }

    static func acceptsDeviceID(_ schema: Value) -> Bool {
        guard case .object(let root) = schema else { return false }
        if case .object(let properties)? = root["properties"], properties["deviceId"] != nil {
            return true
        }
        for combinator in ["oneOf", "anyOf"] {
            if case .array(let branches)? = root[combinator], branches.contains(where: acceptsDeviceID) {
                return true
            }
        }
        return false
    }

    private static func refusal(code: String, message: String) -> CallTool.Result {
        TrailMCPResult.errorResult(TrailMCPErrorPayload(
            code: code,
            message: message,
            retryable: false,
            causes: []
        ))
    }
}
