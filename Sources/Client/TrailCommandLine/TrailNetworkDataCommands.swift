import ArgumentParser
import Foundation
import TrailClient

/// Redacted flow summaries and details from the daemon's traffic ring.
struct NetworkFlowsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "flows",
        abstract: "List retained flows, read one flow, or report its body schemas."
    )

    @Argument(help: "list, detail, or schema.")
    var operation: String = NetworkFlowQueryOperation.list.rawValue

    @Option(name: .long, help: "Traffic identity.")
    var traffic: String

    @Option(name: .long, help: "Flow identity, for detail and schema.")
    var flow: String?

    @Option(name: .long, help: "Most recent flows to list, 1 through 100.")
    var limit: Int = 20

    @Option(
        name: .long,
        help: "List only flows whose URL host contains this text (case-insensitive substring)."
    )
    var host: String?

    @Option(name: .long, help: "List only flows with this HTTP method (case-insensitive, exact).")
    var method: String?

    @Option(
        name: .long,
        help: "List only flows with this status: a code (404) or a class (4xx, 5xx). Flows without a response never match."
    )
    var status: String?

    @Option(name: .long, help: "List only flows whose URL path contains this route text (case-sensitive substring).")
    var route: String?

    @Option(
        name: .long,
        help: "Device that owns the traffic. Optional: the traffic id identifies its device."
    )
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        guard let operation = NetworkFlowQueryOperation(rawValue: self.operation) else {
            throw ValidationError("The operation must be list, detail, or schema.")
        }
        guard (operation == .list) == (flow == nil) else {
            throw ValidationError("--flow is required for detail and schema, and not accepted by list.")
        }
        let trafficID = traffic
        let flowID = flow
        let limit = self.limit
        let filter = NetworkFlowQueryFilter(host: host, method: method, status: status, route: route)
        guard operation == .list || filter.isEmpty else {
            throw ValidationError("--host, --method, --status and --route only apply to list.")
        }
        let explicitDevice = device
        try await runCommand(command: "network.flows", json: json) { environment, output in
            // The traffic id identifies its device, so no selection is needed; an explicit
            // --device still pins it (and the daemon rejects a mismatch).
            let result = try await environment.network.flows(
                explicitDevice,
                trafficID,
                operation,
                flowID,
                limit,
                filter
            )
            try output.success(
                command: "network.flows",
                payload: result,
                json: json,
                human: networkFlowsText(result)
            )
        }
    }
}

/// The retained request or response body of one flow.
struct NetworkBodyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "body",
        abstract: "Read the retained request or response body of one flow."
    )

    @Option(name: .long, help: "Traffic identity.")
    var traffic: String

    @Option(name: .long, help: "Flow identity.")
    var flow: String

    @Option(name: .long, help: "request or response.")
    var direction: String = NetworkBodyDirection.response.rawValue

    @Option(name: .long, help: "Write the body to this file instead of printing it.")
    var output: String?

    @Flag(name: .long, help: "Replace an existing output file.")
    var force = false

    @Flag(
        name: .long,
        help: "Keep the bytes as captured; by default gzip, deflate and br bodies are decoded."
    )
    var raw = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        guard let direction = NetworkBodyDirection(rawValue: self.direction) else {
            throw ValidationError("--direction must be request or response.")
        }
        let trafficID = traffic
        let flowID = flow
        let destination = self.output
        let force = self.force
        let raw = self.raw
        try await runCommand(command: "network.body", json: json) { environment, output in
            let result = try await environment.network.body(trafficID, flowID, direction)
            let reference = result.reference
            let decoded = raw ? nil : result.decodedBody()
            let bytes = decoded?.data ?? result.data
            let encodingNote = decoded.flatMap(networkBodyEncodingNote) ?? ""
            let truncated = reference.truncated
                ? " (truncated: \(reference.capturedCount) of \(reference.byteCount) bytes)"
                : ""
            if let destination {
                let url = URL(fileURLWithPath: destination, relativeTo: environment.currentDirectory)
                    .standardizedFileURL
                try environment.writeFile(bytes, url, force)
                try output.success(
                    command: "network.body",
                    payload: NetworkBodyFile(
                        trafficID: trafficID,
                        flowID: flowID,
                        direction: direction,
                        path: url.path,
                        reference: reference
                    ),
                    json: json,
                    human: "Wrote \(bytes.count) bytes to \(url.path)\(truncated)\(encodingNote)."
                )
                return
            }
            let human = String(data: bytes, encoding: .utf8).map { $0 + truncated }
                ?? "Binary body of \(bytes.count) bytes\(truncated)\(encodingNote); "
                + "pass --output to save it."
            try output.success(
                command: "network.body",
                payload: NetworkBodyOutput(result: result, bytes: bytes, decoded: decoded),
                json: json,
                human: human
            )
        }
    }
}

/// A HAR 1.2 archive of the traffic, written to a file.
struct NetworkHARCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "har",
        abstract: "Export the traffic as a HAR file."
    )

    @Option(name: .long, help: "Traffic identity.")
    var traffic: String

    @Option(name: .long, help: "Destination .har file.")
    var output: String

    @Flag(name: .long, help: "Replace an existing output file.")
    var force = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let trafficID = traffic
        let destination = self.output
        let force = self.force
        try await runCommand(command: "network.har", json: json) { environment, output in
            let result = try await environment.network.har(trafficID)
            let url = URL(fileURLWithPath: destination, relativeTo: environment.currentDirectory)
                .standardizedFileURL
            try environment.writeFile(result.data, url, force)
            try output.success(
                command: "network.har",
                payload: NetworkHARFile(trafficID: trafficID, path: url.path, byteCount: result.data.count),
                json: json,
                human: "Wrote the HAR of \(trafficID) (\(result.data.count) bytes) to \(url.path)."
            )
        }
    }
}

/// Bandwidth, latency, loss, or offline shaping applied to one traffic's traffic.
struct NetworkConditionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "condition",
        abstract: "Read, apply, clear, or reconcile the network condition of a traffic.",
        subcommands: [Status.self, Apply.self, Clear.self, Reconcile.self]
    )

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Read the network condition of a traffic."
        )

        @Option(name: .long, help: "Traffic identity.")
        var traffic: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let trafficID = traffic
            try await networkConditionCommand("network.condition.status", json: json) { environment in
                try await environment.network.conditionState(trafficID)
            }
        }
    }

    struct Apply: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "apply",
            abstract: "Apply a preset profile or custom shaping to a traffic."
        )

        @Option(name: .long, help: "Traffic identity.")
        var traffic: String

        @Option(name: .long, help: "unlimited, wifi, 4g, 3g, edge, offline, or custom.")
        var profile: String

        @Option(name: .long, help: "With custom: downlink in kbps (0 is unlimited).")
        var down: Int = 0

        @Option(name: .long, help: "With custom: uplink in kbps (0 is unlimited).")
        var up: Int = 0

        @Option(name: .long, help: "With custom: added latency in milliseconds.")
        var latency: Int = 0

        @Option(name: .long, help: "With custom: packet loss from 0 through 1.")
        var loss: Double = 0

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            guard let profile = NetworkConditionProfile(rawValue: self.profile) else {
                throw ValidationError("--profile must be unlimited, wifi, 4g, 3g, edge, offline, or custom.")
            }
            let condition = try profile == .custom
                ? NetworkCondition(
                    profile: .custom,
                    downKbps: down,
                    upKbps: up,
                    latencyMilliseconds: latency,
                    loss: loss
                )
                : NetworkCondition.preset(profile)
            let trafficID = traffic
            try await networkConditionCommand("network.condition.apply", json: json) { environment in
                try await environment.network.applyCondition(trafficID, condition)
            }
        }
    }

    struct Clear: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clear",
            abstract: "Remove the network condition of a traffic."
        )

        @Option(name: .long, help: "Traffic identity.")
        var traffic: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let trafficID = traffic
            try await networkConditionCommand("network.condition.clear", json: json) { environment in
                try await environment.network.clearCondition(trafficID)
            }
        }
    }

    struct Reconcile: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "reconcile",
            abstract: "Reapply the traffic's recorded network condition."
        )

        @Option(name: .long, help: "Traffic identity.")
        var traffic: String

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let trafficID = traffic
            try await networkConditionCommand("network.condition.reconcile", json: json) { environment in
                try await environment.network.reconcileCondition(trafficID)
            }
        }
    }
}

private func networkConditionCommand(
    _ command: String,
    json: Bool,
    operation: @escaping @Sendable (TrailCommandEnvironment) async throws -> NetworkConditionState
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let state = try await operation(environment)
        try output.success(
            command: command,
            payload: state,
            json: json,
            human: networkConditionText(state)
        )
    }
}

func networkConditionText(_ state: NetworkConditionState) -> String {
    let condition = state.condition
    let shaping: String =
        switch condition.profile {
        case .unlimited: "unlimited"
        case .offline: "offline"
        default:
            "\(condition.profile.rawValue): down \(condition.downKbps) kbps, up \(condition.upKbps) kbps, "
                + "latency \(condition.latencyMilliseconds) ms, loss \(condition.loss)"
        }
    return "Network condition of \(state.trafficID): \(shaping)."
}

/// Says which encodings were undone, or why the bytes are still encoded.
private func networkBodyEncodingNote(_ decoded: NetworkDecodedBody) -> String? {
    if let undecoded = decoded.undecodedEncoding {
        return " (still \(undecoded)-encoded: no decoder for it; pass --raw to silence this)"
    }
    guard !decoded.decodedEncodings.isEmpty else { return nil }
    let list = decoded.decodedEncodings.joined(separator: ", ")
    return " (decoded \(list)\(decoded.incomplete ? ", incomplete" : ""))"
}

private func networkFlowsText(_ result: NetworkFlowQueryResult) -> String {
    switch result.operation {
    case .list:
        guard !result.flows.isEmpty else { return "No retained flows." }
        return result.flows.map { flow in
            let status = flow.status.map(String.init) ?? "-"
            return "\(flow.flowID)\t\(status)\t\(flow.method ?? "-")\t\(flow.url ?? "-")"
        }.joined(separator: "\n")
    case .detail:
        return result.events.map { event in
            var line = "\(event.kind.rawValue)\t\(event.observedAt)"
            if let method = event.method { line += "\t\(method)" }
            if let url = event.url { line += "\t\(url)" }
            if let status = event.status { line += "\t\(status)" }
            if let body = event.body { line += "\tbody \(body.byteCount) bytes" }
            if let error = event.errorMessage { line += "\t\(error)" }
            return line
        }.joined(separator: "\n")
    case .schema:
        return result.schemas.map { schema in
            "\(schema.direction.rawValue)\t\(schema.contentType ?? "-")\t"
                + (schema.schemaAvailable ? "schema available" : schema.reason)
        }.joined(separator: "\n")
    }
}

/// The body as the command returns it: decoded unless `--raw`; `reference` always describes the
/// captured (encoded) bytes.
private struct NetworkBodyOutput: Encodable {
    let trafficID: String
    let reference: NetworkBodyReference
    let data: Data
    let protocolVersion: TrailProtocolVersion
    let decodedEncodings: [String]
    let undecodedEncoding: String?
    let incomplete: Bool

    init(result: NetworkBodyReadResult, bytes: Data, decoded: NetworkDecodedBody?) {
        trafficID = result.trafficID
        reference = result.reference
        data = bytes
        protocolVersion = result.protocolVersion
        decodedEncodings = decoded?.decodedEncodings ?? []
        undecodedEncoding = decoded?.undecodedEncoding
        incomplete = decoded?.incomplete ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case trafficID = "trafficId"
        case reference, data, protocolVersion, decodedEncodings, undecodedEncoding, incomplete
    }
}

private struct NetworkBodyFile: Encodable {
    let trafficID: String
    let flowID: String
    let direction: NetworkBodyDirection
    let path: String
    let reference: NetworkBodyReference

    private enum CodingKeys: String, CodingKey {
        case trafficID = "trafficId"
        case flowID = "flowId"
        case direction, path, reference
    }
}

private struct NetworkHARFile: Encodable {
    let trafficID: String
    let path: String
    let byteCount: Int

    private enum CodingKeys: String, CodingKey {
        case trafficID = "trafficId"
        case path, byteCount
    }
}
