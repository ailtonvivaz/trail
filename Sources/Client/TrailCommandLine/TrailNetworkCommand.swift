import ArgumentParser
import Foundation
import TrailClient

struct NetworkCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "network",
        abstract: "Configure and inspect Network hooks for an application.",
        subcommands: [
            NetworkConfigureCommand.self,
            NetworkClearCommand.self,
            NetworkProbeCommand.self,
            NetworkEventsCommand.self,
            NetworkTrafficCommand.self,
            NetworkFlowsCommand.self,
            NetworkBodyCommand.self,
            NetworkHARCommand.self,
            NetworkConditionCommand.self,
        ]
    )
}

struct NetworkTrafficCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "traffic",
        abstract: "Manage the long-lived Network traffic lifecycle.",
        subcommands: [
            NetworkTrafficStartCommand.self,
            NetworkTrafficStatusCommand.self,
            NetworkTrafficStopCommand.self,
        ]
    )
}

struct NetworkTrafficStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Start or reattach Network traffic for one application."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Application bundle identifier whose traffic is captured.")
    var app: String

    @Option(name: .long, help: "Optional stable traffic identity. Generated when omitted.")
    var traffic: String?

    @Flag(
        name: .long,
        help: "Relaunch the app when the traffic needs it to attach, then wait until it intercepts."
    )
    var relaunch = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.traffic.start", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let state = try await environment.startNetworkTraffic(
                selected.deviceID,
                app,
                traffic,
                relaunch
            )
            try output.success(
                command: "network.traffic.start",
                payload: state,
                json: json,
                human: networkTrafficDescription(state)
            )
        }
    }
}

struct NetworkTrafficStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Read the live Network traffic state for one device."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.traffic.status", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let state = try await environment.networkTrafficState(selected.deviceID)
            try output.success(
                command: "network.traffic.status",
                payload: state,
                json: json,
                human: networkTrafficDescription(state)
            )
        }
    }
}

struct NetworkTrafficStopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop Network traffic and release its device Session."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.traffic.stop", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let state = try await environment.stopNetworkTraffic(selected.deviceID)
            try output.success(
                command: "network.traffic.stop",
                payload: state,
                json: json,
                human: networkTrafficDescription(state)
            )
        }
    }
}

private func networkTrafficDescription(_ state: NetworkTrafficState) -> String {
    guard state.lifecycle != .off else {
        let reason = state.reason.map { " Reason: \($0)." } ?? ""
        return "Network traffic is off for \(state.deviceID).\(reason)"
    }
    let traffic = state.trafficID ?? "pending"
    let application = state.applicationID ?? "unknown application"
    let connections = state.openConnectionCount == 1
        ? "1 open connection"
        : "\(state.openConnectionCount) open connections"
    let reason = state.reason.map { " Reason: \($0)." } ?? ""
    return "Network traffic \(traffic) is \(state.lifecycle.rawValue) for \(application) "
        + "on \(state.deviceID) (\(connections)).\(reason)\n"
        + "Source: \(networkTrafficSourceDescription(state))"
}

/// The origin is always stated, so nobody mistakes JavaScript traffic for the proxy capture.
func networkTrafficSourceDescription(_ state: NetworkTrafficState) -> String {
    switch state.source {
    case .javascript:
        let endpoint = state.inspector?.endpoint ?? "Metro"
        let version = state.inspector?.reactNativeVersion.map { ", React Native \($0)" } ?? ""
        return "JavaScript via Metro (\(endpoint)\(version)); no proxy."
    case .proxy, nil:
        return "proxy" + (state.proxy.map { " (\($0))" } ?? "") + "."
    }
}

struct NetworkEventsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "events",
        abstract: "Follow Network events for one configured traffic: the retained ones first, then live."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Traffic identity whose events are followed.")
    var traffic: String

    @Flag(name: .long, help: "Emit event envelopes as NDJSON.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.events", json: json) { environment, output in
            let trafficID = try validatedNetworkTrafficID(traffic)
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let stream = try await environment.openNetworkEvents(
                selected.deviceID,
                trafficID
            )

            do {
                try writeNetworkOpened(stream.opened, json: json, environment: environment)
                let termination = try await consumeNetworkEvents(
                    stream,
                    json: json,
                    environment: environment
                )
                if termination != .interrupted {
                    try await stream.close()
                }
            } catch {
                do {
                    try await stream.close()
                } catch {
                    output.cleanupFailure(error, operation: "Network event stream close")
                }
                throw error
            }
        }
    }
}

private enum NetworkEventsTermination: Equatable, Sendable {
    case interrupted
    case remoteClosed
}

private struct NetworkEventsEndedWithoutTerminal: Error {}

private func consumeNetworkEvents(
    _ stream: TrailCommandNetworkEventStream,
    json: Bool,
    environment: TrailCommandEnvironment
) async throws -> NetworkEventsTermination {
    try await withThrowingTaskGroup(of: NetworkEventsTermination.self) { group in
        group.addTask {
            try await stream.consumeEvents { event in
                try writeNetworkEvent(event, json: json, environment: environment)
                if case .closed = event {
                    throw NetworkEventsEndedWithoutTerminal()
                }
            }
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "Network live events ended without a terminal event.",
                retryable: true
            )
        }
        group.addTask {
            await environment.waitForInterrupt()
            try Task.checkCancellation()
            return .interrupted
        }

        do {
            guard let first = try await group.next() else {
                throw TrailClientError(
                    code: .internal,
                    message: "Network live events had no active task."
                )
            }
            if first == .interrupted {
                try await stream.close()
                group.cancelAll()
                return .interrupted
            }
            group.cancelAll()
            return first
        } catch is NetworkEventsEndedWithoutTerminal {
            group.cancelAll()
            return .remoteClosed
        }
    }
}

private func validatedNetworkTrafficID(_ value: String) throws -> String {
    guard !value.isEmpty,
          value.utf8.count <= 255,
          value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The Network traffic ID is invalid.",
            details: [.init(key: "field", value: "trafficId")]
        )
    }
    return value
}

private func writeNetworkOpened(
    _ opened: NetworkEventStreamOpened,
    json: Bool,
    environment: TrailCommandEnvironment
) throws {
    if json {
        try writeNetworkNDJSON(
            NetworkEventsEnvelope(type: "network.events.opened", data: opened),
            environment: environment
        )
    } else {
        try environment.writeStreamOutput(
            "Network events opened for \(opened.deviceID) "
                + "(traffic \(opened.trafficID), stream \(opened.streamID)).\n"
        )
    }
}

private func writeNetworkEvent(
    _ event: NetworkEventStreamEvent,
    json: Bool,
    environment: TrailCommandEnvironment
) throws {
    switch event {
    case let .event(sequence, networkEvent):
        if json {
            try writeNetworkNDJSON(
                NetworkEventsSequencedEnvelope(
                    type: "network.events.event",
                    sequence: sequence,
                    data: networkEvent
                ),
                environment: environment
            )
        } else {
            try environment.writeStreamOutput(networkEventDescription(networkEvent) + "\n")
        }
    case let .dropped(sequence, count):
        if json {
            try writeNetworkNDJSON(
                NetworkEventsSequencedEnvelope(
                    type: "network.events.dropped",
                    sequence: sequence,
                    data: NetworkEventsDroppedData(count: count)
                ),
                environment: environment
            )
        } else {
            try environment.writeStreamOutput("Network events dropped: \(count).\n")
        }
    case let .closed(sequence, reason):
        if json {
            try writeNetworkNDJSON(
                NetworkEventsSequencedEnvelope(
                    type: "network.events.closed",
                    sequence: sequence,
                    data: NetworkEventsClosedData(reason: reason)
                ),
                environment: environment
            )
        } else {
            try environment.writeStreamOutput("Network events closed: \(reason.rawValue).\n")
        }
    }
}

private func networkEventDescription(_ event: NetworkEvent) -> String {
    switch event.kind {
    case .request:
        return "request flow=\(event.flowID) method=\(event.method ?? "-") url=\(event.url ?? "-")"
    case .response:
        return "response flow=\(event.flowID) status=\(event.status.map(String.init) ?? "-")"
    case .timing:
        let total = event.timing?.totalMilliseconds.map { String($0) } ?? "-"
        return "timing flow=\(event.flowID) totalMilliseconds=\(total)"
    case .error:
        return "error flow=\(event.flowID) stage=\(event.failureStage?.rawValue ?? "unknown") "
            + "message=\(event.errorMessage ?? "-")"
    }
}

private struct NetworkEventsEnvelope<Data: Encodable>: Encodable {
    let type: String
    let data: Data
}

private struct NetworkEventsSequencedEnvelope<Data: Encodable>: Encodable {
    let type: String
    let sequence: UInt64
    let data: Data
}

private struct NetworkEventsDroppedData: Encodable {
    let count: UInt64
}

private struct NetworkEventsClosedData: Encodable {
    let reason: NetworkEventStreamCloseReason
}

private func writeNetworkNDJSON<Value: Encodable>(
    _ value: Value,
    environment: TrailCommandEnvironment
) throws {
    do {
        let data = try JSONEncoder().encode(value)
        guard let line = String(data: data, encoding: .utf8) else {
            throw TrailClientError(
                code: .internal,
                message: "Network live event output could not be encoded."
            )
        }
        try environment.writeStreamOutput(line + "\n")
    } catch let error as TrailClientError {
        throw error
    } catch {
        throw TrailClientError(
            code: .internal,
            message: "Network live event output could not be encoded."
        )
    }
}

struct NetworkConfigureCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "configure",
        abstract: "Configure proxy injection for an application on one device."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Proxy host visible from the application.")
    var host = "127.0.0.1"

    @Option(name: .long, help: "Proxy TCP port.")
    var port: Int

    @Option(name: .long, help: "Optional CA certificate path to install.")
    var caCert: String?

    @Option(name: .long, help: "Traffic identity used to correlate hook events.")
    var traffic: String

    @Option(name: .long, help: "Application bundle identifier allowed to load the hook.")
    var app: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.configure", json: json) { environment, output in
            let configuration = try NetworkProxyConfiguration(
                host: host,
                port: port,
                caCertificatePath: caCert,
                trafficID: traffic,
                applicationID: app
            )
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.configureNetworkProxy(
                selected.deviceID,
                configuration
            )
            try output.success(
                command: "network.configure",
                payload: result,
                json: json,
                human: "Network proxy \(result.proxy) configured via \(result.mechanism). "
                    + (result.requiresRelaunch ? "Relaunch the application to activate it." : "")
            )
        }
    }
}

struct NetworkClearCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Disable Network proxy injection on one device."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.clear", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.clearNetworkProxy(selected.deviceID)
            try output.success(
                command: "network.clear",
                payload: result,
                json: json,
                human: "Network proxy injection cleared for \(result.deviceID)."
            )
        }
    }
}

struct NetworkProbeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "probe",
        abstract: "Verify that Network hooks are active in an application process."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Expected traffic identity.")
    var traffic: String

    @Option(name: .long, help: "Expected application bundle identifier.")
    var app: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network.probe", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.probeNetworkProxy(
                selected.deviceID,
                traffic,
                app
            )
            let state = result.verified ? "active" : "inactive"
            let detail = result.reason.map { " (\($0))" } ?? ""
            try output.success(
                command: "network.probe",
                payload: result,
                json: json,
                human: "Network hooks are \(state) for \(result.deviceID)\(detail)."
            )
        }
    }
}
