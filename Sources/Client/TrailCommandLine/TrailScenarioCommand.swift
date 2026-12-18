import ArgumentParser
import Foundation
import TrailClient

/// The Scenario calls the CLI makes, injectable for tests (`TrailCommandEnvironment.scenario`).
struct TrailCLIScenarioOperations: Sendable {
    var validate: @Sendable (_ source: String, _ fileName: String) async throws -> TrailScenarioValidation
    var start: @Sendable (_ deviceID: String, _ source: String, _ fileName: String, _ env: [String: String]) async throws
        -> TrailScenarioRunStart
    var follow: @Sendable (
        _ deviceID: String,
        _ runID: String,
        _ progress: @escaping @Sendable (TrailScenarioRunResult) async -> Void
    ) async throws -> TrailScenarioRunResult
    var read: @Sendable (TrailScenarioRunSelector) async throws -> TrailScenarioRunResult
    var cancel: @Sendable (TrailScenarioRunSelector) async throws -> TrailScenarioRunResult
    var schema: @Sendable () async throws -> Data

    static let unconfigured = TrailCLIScenarioOperations(
        validate: { _, _ in throw unconfiguredError() },
        start: { _, _, _, _ in throw unconfiguredError() },
        follow: { _, _, _ in throw unconfiguredError() },
        read: { _ in throw unconfiguredError() },
        cancel: { _ in throw unconfiguredError() },
        schema: { throw unconfiguredError() }
    )

    static func live(_ client: TrailClient) -> Self {
        Self(
            validate: { try await client.validateScenario(source: $0, fileName: $1) },
            start: { try await client.startScenarioRun(deviceID: $0, source: $1, fileName: $2, environment: $3) },
            follow: { try await client.followScenarioRun(deviceID: $0, runID: $1, progress: $2) },
            read: { try await client.readScenarioRun($0) },
            cancel: { try await client.cancelScenarioRun($0) },
            schema: { try await client.scenarioSchema() }
        )
    }

    private static func unconfiguredError() -> TrailClientError {
        TrailClientError(code: .internal, message: "No scenario operation was configured.")
    }
}

struct ScenarioCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scenario",
        abstract: "Validate, run and describe Scenario files (.trail, YAML).",
        subcommands: [Validate.self, Run.self, Show.self, Cancel.self, Schema.self]
    )

    /// Exit codes: 0 valid/passed, 1 the command failed, 2 the file is invalid or the Run failed
    /// (output already printed), as `trail wait` does for a condition that did not hold.
    static let notPassedExitCode: Int32 = 2

    struct Validate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "validate",
            abstract: "Check Scenario files without touching a device; errors print as file:line:column."
        )
        @Argument(help: "Scenario files.") var files: [String]
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            var allValid = true
            let files = files
            let json = json
            try await runCommand(command: "scenario.validate", json: json) { environment, output in
                guard !files.isEmpty else {
                    throw TrailClientError(code: .invalidArgument, message: "Pass at least one Scenario file.")
                }
                var results: [ScenarioValidationOutput] = []
                var human: [String] = []
                for file in files {
                    let source = try readScenarioFile(file, environment: environment)
                    let result = try await environment.scenario.validate(source, file)
                    results.append(ScenarioValidationOutput(file: file, result: result.brief))
                    if result.valid {
                        human.append("\(file): valid (\(result.summary?.steps ?? 0) steps)" + result.erasureWarning)
                    } else {
                        allValid = false
                        human += result.diagnostics.map { $0.formatted(fileName: file) }
                    }
                }
                try output.success(
                    command: "scenario.validate",
                    payload: results,
                    json: json,
                    human: human.joined(separator: "\n")
                )
            }
            if !allValid { throw ExitCode(ScenarioCommand.notPassedExitCode) }
        }
    }

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run",
            abstract: "Run a Scenario. On a physical device, erasing app data needs --confirm. Press Ctrl-C to cancel."
        )
        @OptionGroup var confirmation: TrailConfirmationOptions
        @Argument(help: "Scenario file.") var file: String
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Option(name: .long, help: "A variable value, NAME=value. Repeatable; wins over --env-file and the environment.")
        var env: [String] = []
        @Option(name: .customLong("env-file"), help: "A file of NAME=value lines.") var envFile: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            var passed = true
            let file = file
            let device = device
            let env = env
            let confirmed = confirmation.confirm
            let envFile = envFile
            let json = json
            try await runCommand(command: "scenario.run", json: json) { environment, output in
                let source = try readScenarioFile(file, environment: environment)
                let validation = try await environment.scenario.validate(source, file)
                guard validation.valid, let summary = validation.summary else {
                    passed = false
                    try output.success(
                        command: "scenario.run",
                        payload: ScenarioValidationOutput(file: file, result: validation.brief),
                        json: json,
                        human: validation.diagnostics.map { $0.formatted(fileName: file) }.joined(separator: "\n")
                    )
                    return
                }
                var explicit: [String: String] = [:]
                for assignment in env {
                    let (name, value) = try TrailScenarioEnvironment.parseAssignment(assignment)
                    explicit[name] = value
                }
                let envFileContents = try envFile.map { try readScenarioFile($0, environment: environment) }
                let values = try TrailScenarioEnvironment.gather(
                    variables: summary.variables,
                    explicit: explicit,
                    envFileContents: envFileContents,
                    process: environment.variables
                )
                let selected = try await selectDevice(explicitDeviceID: device, environment: environment, output: output)
                let started = try await TrailCallConfirmation.$isConfirmed.withValue(confirmed) {
                    try await environment.scenario.start(selected.deviceID, source, file, values)
                }
                guard let run = started.run else {
                    passed = false
                    try output.success(
                        command: "scenario.run",
                        payload: started,
                        json: json,
                        human: started.diagnostics.map { $0.formatted(fileName: file) }.joined(separator: "\n")
                    )
                    return
                }
                if !json {
                    environment.writeStandardError("Running \(run.scenario.name) (\(run.id)) on \(run.device.name ?? run.device.id) (\(run.steps.count) steps)\n")
                }
                let printer = ScenarioStepPrinter()
                let deviceID = run.device.id
                let final = try await withThrowingTaskGroup(of: TrailScenarioRunResult?.self) { group in
                    group.addTask {
                        try await environment.scenario.follow(deviceID, run.id) { result in
                            guard !json else { return }
                            for line in printer.newLines(result.run) {
                                environment.writeStandardError(line + "\n")
                            }
                        }
                    }
                    group.addTask {
                        await environment.waitForInterrupt()
                        return nil
                    }
                    let first = try await group.next() ?? nil
                    group.cancelAll()
                    if let first { return first }
                    // Ctrl-C: the Run belongs to the daemon; cancel it and report where it stopped.
                    return try await environment.scenario.cancel(.run(run.id))
                }
                passed = final.run.passed
                try output.success(
                    command: "scenario.run",
                    payload: final.brief,
                    json: json,
                    human: ScenarioStepPrinter.summary(final)
                )
            }
            if !passed { throw ExitCode(ScenarioCommand.notPassedExitCode) }
        }
    }

    /// The Run a subcommand acts on: the id when given, else the one on the selected device.
    private static func selectRun(
        _ runID: String?,
        device: String?,
        environment: TrailCommandEnvironment,
        output: TrailCommandOutput
    ) async throws -> TrailScenarioRunSelector {
        if let runID {
            guard device == nil else {
                throw TrailClientError(code: .invalidArgument, message: "Pass a Run id or --device, not both.")
            }
            return .run(runID)
        }
        return .device(try await selectDevice(explicitDeviceID: device, environment: environment, output: output).deviceID)
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Show a Run: the one on the device now (or the last one there), or any Run by id."
        )
        @Argument(help: "Run id. Without it, the device's Run.") var runID: String?
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            let (runID, device, json) = (runID, device, json)
            try await runCommand(command: "scenario.show", json: json) { environment, output in
                let selector = try await ScenarioCommand.selectRun(runID, device: device, environment: environment, output: output)
                let result = try await environment.scenario.read(selector)
                let steps = ScenarioStepPrinter().newLines(result.run)
                try output.success(
                    command: "scenario.show",
                    payload: result.brief,
                    json: json,
                    human: (steps + [ScenarioStepPrinter.summary(result)]).joined(separator: "\n")
                )
            }
        }
    }

    struct Cancel: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cancel",
            abstract: "Cancel the Run on the device, whoever started it, or a Run by id."
        )
        @Argument(help: "Run id. Without it, the device's Run.") var runID: String?
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            let (runID, device, json) = (runID, device, json)
            try await runCommand(command: "scenario.cancel", json: json) { environment, output in
                let selector = try await ScenarioCommand.selectRun(runID, device: device, environment: environment, output: output)
                let result = try await environment.scenario.cancel(selector)
                try output.success(
                    command: "scenario.cancel",
                    payload: result.brief,
                    json: json,
                    human: ScenarioStepPrinter.summary(result)
                )
            }
        }
    }

    struct Schema: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "schema",
            abstract: "Print the JSON Schema of Scenario files (for editors: yaml-language-server)."
        )
        @Option(name: .long, help: "Write the schema to this file instead of standard output.") var output: String?
        @Flag(name: .long, help: "Replace --output when it exists.") var force = false

        mutating func run() async throws {
            let destination = output
            let force = force
            try await runCommand(command: "scenario.schema", json: false) { environment, _ in
                let schema = try await environment.scenario.schema()
                if let destination {
                    let url = URL(fileURLWithPath: destination, relativeTo: environment.currentDirectory)
                    try environment.writeFile(schema, url, force)
                    environment.writeStandardError("Wrote \(url.path)\n")
                } else {
                    environment.writeStandardOutput(String(decoding: schema, as: UTF8.self) + "\n")
                }
            }
        }
    }
}

struct ScenarioValidationOutput: Encodable {
    let file: String
    let result: TrailScenarioValidation
}

func readScenarioFile(_ path: String, environment: TrailCommandEnvironment) throws -> String {
    let url = URL(fileURLWithPath: path, relativeTo: environment.currentDirectory)
    do {
        return try TrailTextFile.read(url, label: path)
    } catch let failure as TrailTextFile.Failure {
        throw TrailClientError(
            code: .invalidArgument,
            message: failure.message,
            details: [.init(key: "path", value: url.path)]
        )
    }
}

/// Prints each step once, when it reaches its verdict: `✓ 3 tap value "Salvar"  412 ms`.
final class ScenarioStepPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var printed: Set<Int> = []

    func newLines(_ run: TrailScenarioRun) -> [String] {
        lock.withLock {
            run.steps.compactMap { step -> String? in
                guard ["passed", "failed", "skipped"].contains(step.verdict), !printed.contains(step.index) else {
                    return nil
                }
                printed.insert(step.index)
                return Self.line(step)
            }
        }
    }

    static func line(_ step: TrailScenarioRun.Step) -> String {
        let mark = switch step.verdict {
        case "passed": "✓"
        case "failed": "✗"
        default: "–"
        }
        var text = "\(mark) \(step.index + 1) \(step.title ?? step.summary)"
        if let duration = step.durationMilliseconds { text += "  \(duration) ms" }
        if step.verdict == "failed" {
            let place = step.line.map { " (line \($0))" } ?? ""
            text += "\n    \(step.code ?? "failed")\(place): \(step.message ?? "")"
        }
        return text
    }

    static func summary(_ result: TrailScenarioRunResult) -> String {
        let run = result.run
        let count = { (verdict: String) in run.steps.filter { $0.verdict == verdict }.count }
        var text = "\(run.verdict.uppercased()) \(run.scenario.name): \(count("passed")) passed, \(count("failed")) failed, \(count("skipped")) skipped"
        if let error = run.error { text += "\n\(error.code): \(error.message)" }
        if let directory = result.runDirectory { text += "\nRun: \(directory)" }
        return text
    }
}
