import Foundation
import TrailAPITypes

// Scenario: the daemon reads, validates and runs; every surface (CLI,
// MCP, Desktop) goes through these calls, so they behave the same.

extension TrailClient {
    public func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation {
        try await withEnsuredHostWire {
            try await $0.validateScenario(source: source, fileName: fileName)
        }
    }

    /// Starts a Run and returns at once: the Run (every step pending) or the file's diagnostics.
    public func startScenarioRun(
        deviceID: String,
        source: String,
        fileName: String,
        environment: [String: String]
    ) async throws -> TrailScenarioRunStart {
        // Starting a Run is not idempotent. Never negotiate down or replay a start on a refreshed endpoint.
        let host = try requireHostServices()
        let state = try await ensureDaemonState()
        guard state.registry.protocolVersion == .current, state.endpoint.protocolVersion == .current else {
            throw TrailClientError(code: .protocolMismatch, message: "Update the daemon before running a Scenario.")
        }
        return try await host.wireFactory.makeClient(for: state.endpoint.naming(clientName)).startScenarioRun(
            deviceID: deviceID,
            source: source,
            fileName: fileName,
            environment: environment,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    public func readScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult {
        try await withEnsuredHostWire {
            try await $0.readScenarioRun(selector)
        }
    }

    /// Cancels a Run, whoever started it, and returns it ended. A finished Run comes back as is.
    public func cancelScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult {
        try await withEnsuredHostWire {
            try await $0.cancelScenarioRun(selector)
        }
    }

    /// The JSON Schema of a Scenario file, pretty-printed.
    public func scenarioSchema() async throws -> Data {
        try await withEnsuredHostWire {
            try await $0.scenarioSchema()
        }
    }

    /// Follows a started Run on the `scenarioRun` topic until its verdict or `deadline`, calling
    /// `progress` with every new state of it. Returns the last state seen (finished unless the
    /// deadline came first). If the channel drops, the Run is read once by id so a verdict reached
    /// meanwhile is not missed. CLI and MCP both wait through here.
    public func followScenarioRun(
        deviceID: String,
        runID: String,
        deadline: ContinuousClock.Instant? = nil,
        progress: @escaping @Sendable (TrailScenarioRunResult) async -> Void = { _ in }
    ) async throws -> TrailScenarioRunResult {
        let initial = try await readScenarioRun(.run(runID))
        if initial.run.isFinished { return initial }
        let client = self
        return try await withThrowingTaskGroup(of: TrailScenarioRunResult?.self) { group in
            group.addTask {
                var current = initial
                for try await observed in client.observe(.scenarioRun(deviceID: deviceID)) {
                    switch observed {
                    case let .value(observed, _):
                        // The topic leaves out where the Run is written; the answer to the read has it.
                        let result = TrailScenarioRunResult(run: observed.run, runDirectory: initial.runDirectory)
                        if result.run.id != runID {
                            // Another Run took the device's topic: ours may have ended unseen.
                            let stored = try await client.readScenarioRun(.run(runID))
                            if stored.run.isFinished { return stored }
                            continue
                        }
                        guard result != current else { continue }
                        current = result
                        await progress(result)
                        if result.run.isFinished { return result }
                    case .current, .stale, .event, .dropped, .resynchronized:
                        continue
                    }
                }
                // The subscription ended for good: the stored Run says where it got to.
                return try await client.readScenarioRun(.run(runID))
            }
            if let deadline {
                group.addTask {
                    try await Task.sleep(until: deadline)
                    return nil
                }
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            if let first { return first }
            return try await client.readScenarioRun(.run(runID))
        }
    }
}

public extension TrailObservationTopic where Value == TrailScenarioRunResult {
    /// The device's latest Scenario Run, after every change the runner makes.
    static func scenarioRun(deviceID: String) -> Self {
        TrailObservationTopic(
            name: "scenarioRun",
            deviceID: deviceID,
            wire: Components.Schemas.ScenarioRunResponse.self
        ) { source in
            try JSONDecoder().decode(TrailScenarioRunResult.self, from: JSONEncoder().encode(source))
        }
    }
}

/// The variable values a client sends with a Run, gathered the same way by every surface:
/// explicit values (`--env NAME=value`) win over an env file, which wins over the client's own
/// process environment. Only declared names are taken from the file and the process; an explicit
/// undeclared name is sent as is, so the daemon refuses it by name.
public enum TrailScenarioEnvironment {
    public static func gather(
        variables: [TrailScenarioVariable],
        explicit: [String: String],
        envFileContents: String? = nil,
        process: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> [String: String] {
        let file = try envFileContents.map(parseEnvFile) ?? [:]
        var values = explicit
        for variable in variables where values[variable.name] == nil {
            if let value = file[variable.name] ?? process[variable.name] {
                values[variable.name] = value
            }
        }
        return values
    }

    /// `NAME=value` per line; blank lines and `#` comments skipped; `export ` and one pair of
    /// matching quotes around the value removed.
    public static func parseEnvFile(_ contents: String) throws -> [String: String] {
        var values: [String: String] = [:]
        for (number, rawLine) in contents.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst("export ".count)) }
            guard let equals = line.firstIndex(of: "=") else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Env file line \(number + 1) is not NAME=value."
                )
            }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: equals)...])
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            values[name] = value
        }
        return values
    }

    /// `NAME=value` from a flag.
    public static func parseAssignment(_ text: String) throws -> (String, String) {
        guard let equals = text.firstIndex(of: "="), equals != text.startIndex else {
            throw TrailClientError(code: .invalidArgument, message: "Expected NAME=value, found \"\(text)\".")
        }
        return (String(text[..<equals]), String(text[text.index(after: equals)...]))
    }
}
