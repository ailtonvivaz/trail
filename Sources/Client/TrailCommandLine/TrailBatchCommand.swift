import ArgumentParser
import Foundation
import TrailClient
import TrailToolCalls

/// The batch calls the CLI makes, injectable for tests (`TrailCommandEnvironment.batch`).
struct TrailCLIBatchOperations: Sendable {
    var run: @Sendable (_ deviceID: String, _ steps: [TrailActionBatchStep], _ secrets: [String: String], _ batchID: String)
        async throws -> TrailActionBatchResult
    var read: @Sendable (_ batchID: String) async throws -> TrailActionBatchDetail
    var cancel: @Sendable (_ batchID: String) async throws -> TrailActionBatchResult
    var assertElement: @Sendable (
        _ deviceID: String,
        _ applicationID: String?,
        _ condition: ElementWaitCondition,
        _ timeoutMilliseconds: UInt64,
        _ pollIntervalMilliseconds: UInt64
    ) async throws -> TrailElementAssertion

    static let unconfigured = TrailCLIBatchOperations(
        run: { _, _, _, _ in throw unconfiguredError() },
        read: { _ in throw unconfiguredError() },
        cancel: { _ in throw unconfiguredError() },
        assertElement: { _, _, _, _, _ in throw unconfiguredError() }
    )

    static func live(_ client: TrailClient) -> Self {
        Self(
            run: { deviceID, steps, secrets, batchID in
                // `@eN` in a step means what this client's last screen showed, as with `trail tap @e3`.
                try await client.runActionBatch(
                    deviceID: deviceID,
                    steps: steps,
                    secrets: secrets,
                    batchID: batchID,
                    agentEvidence: true
                )
            },
            read: { try await client.readActionBatch(batchID: $0) },
            cancel: { try await client.cancelActionBatch(batchID: $0) },
            assertElement: { deviceID, applicationID, condition, timeout, poll in
                try await client.assertElement(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    condition: condition,
                    timeoutMilliseconds: timeout,
                    pollIntervalMilliseconds: poll,
                    agentEvidence: true
                )
            }
        )
    }

    private static func unconfiguredError() -> TrailClientError {
        TrailClientError(code: .internal, message: "No batch operation was configured.")
    }
}

struct BatchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "batch",
        abstract: "Run several known steps in one call, and read a batch by id.",
        subcommands: [Run.self, Show.self]
    )

    /// Exit codes: 0 passed, 1 the command failed, 2 a step failed or the batch was cancelled.
    static let notPassedExitCode: Int32 = 2

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run",
            abstract: "Run up to 20 steps from a JSON file (or - for standard input). Press Ctrl-C to cancel.",
            discussion: """
            The file is a list of steps, or an object with "steps". A step is one tool with its MCP \
            arguments, plus optional id, title and timeout:

              [{"fill": {"query": "@e3", "text": "Ada"}}, {"tap": {"query": "Save"}, "timeout": "5s"}]

            Each step runs through its own call and the batch stops at the first failure. ${NAME} in a \
            step comes from --env, --env-file or TRAIL_VAR_NAME in the environment; its value never comes \
            back. On a physical device, erasing app data needs --confirm.
            """
        )
        @OptionGroup var confirmation: TrailConfirmationOptions
        @Argument(help: "JSON file of steps, or - for standard input.") var file: String
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Option(name: .long, help: "A variable value, NAME=value. Repeatable; wins over --env-file and TRAIL_VAR_NAME.")
        var env: [String] = []
        @Option(name: .customLong("env-file"), help: "A file of NAME=value lines.") var envFile: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            var passed = true
            let options = self
            let confirmed = confirmation.confirm
            try await runCommand(command: "batch.run", json: json) { environment, output in
                let source: Data = options.file == "-"
                    ? try environment.readStandardInput()
                    : Data(try readScenarioFile(options.file, environment: environment).utf8)
                let steps = try BatchCommand.steps(from: source)
                var explicit: [String: String] = [:]
                if let envFile = options.envFile {
                    explicit = try TrailScenarioEnvironment.parseEnvFile(readScenarioFile(envFile, environment: environment))
                }
                for assignment in options.env {
                    let (name, value) = try TrailScenarioEnvironment.parseAssignment(assignment)
                    explicit[name] = value
                }
                let secrets = try TrailActionBatchVariables.resolve(
                    steps: steps,
                    explicit: explicit,
                    environment: environment.variables
                )
                let selected = try await selectDevice(
                    explicitDeviceID: options.device,
                    environment: environment,
                    output: output
                )
                let batchID = UUID().uuidString.lowercased()
                let result = try await withThrowingTaskGroup(of: TrailActionBatchResult?.self) { group in
                    group.addTask {
                        try await TrailCallConfirmation.$isConfirmed.withValue(confirmed) {
                            try await environment.batch.run(selected.deviceID, steps, secrets, batchID)
                        }
                    }
                    group.addTask {
                        await environment.waitForInterrupt()
                        return nil
                    }
                    let first = try await group.next() ?? nil
                    group.cancelAll()
                    if let first { return first }
                    // Ctrl-C: stop the batch before its next step and report where it stopped.
                    return try await environment.batch.cancel(batchID)
                }
                passed = result.verdict == .passed
                try output.result(
                    command: "batch.run",
                    json: options.json,
                    brief: ActionBatchBrief(result),
                    human: batchBriefDescription(result)
                )
            }
            if !passed { throw ExitCode(BatchCommand.notPassedExitCode) }
        }
    }

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Show a batch from the last hour by id, with the full answer of each step that ran."
        )
        @Argument(help: "Batch id, from `trail batch run`.") var batchID: String
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            let batchID = batchID
            let json = json
            try await runCommand(command: "batch.show", json: json) { environment, output in
                let detail = try await environment.batch.read(batchID)
                try output.success(
                    command: "batch.show",
                    payload: detail,
                    json: json,
                    human: batchBriefDescription(detail.result)
                )
            }
        }
    }

    /// A JSON list of steps, or an object with `steps`.
    static func steps(from data: Data) throws -> [TrailActionBatchStep] {
        let value: ToolCallValue
        do {
            value = try JSONDecoder().decode(ToolCallValue.self, from: data)
        } catch {
            throw TrailClientError(code: .invalidArgument, message: "The batch file is not valid JSON.")
        }
        var list = value
        if case let .object(object) = value, let steps = object["steps"], object.count == 1 { list = steps }
        guard case let .array(items) = list else {
            throw TrailClientError(
                code: .invalidArgument,
                message: #"A batch file is a list of steps, or an object with "steps"."#
            )
        }
        return try items.enumerated().map { offset, item in
            guard case let .object(step) = item else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: #"Step \#(offset + 1) is not an object such as {"tap": {"query": "Save"}}."#,
                    details: [.init(key: "step", value: String(offset + 1))]
                )
            }
            return step
        }
    }
}

struct AssertCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "assert",
        abstract: "Check a condition on screen: passed or not.",
        subcommands: [AssertElementCommand.self]
    )
}

struct AssertElementCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "element",
        abstract: "Check that an element appears, disappears, is actionable, or has a text. Exits 2 when it does not.",
        discussion: """
        Waits up to --timeout-ms for the condition, then answers passed or not. A screen that cannot \
        be read is an error (exit 1), never a failed assertion.
        """
    )

    @Argument(help: "appears, disappears, actionable, or has-text.") var until: String
    @Argument(help: "Exact accessibility ID or visible text (same as `trail tap`).") var value: String?
    @OptionGroup var selector: ElementSelectorOptions
    @Option(name: .long, help: "Text the element must show; only with has-text.") var text: String?
    @Option(name: .long, help: TrailCLIHelp.device) var device: String?
    @Option(name: .long, help: "App to read. Defaults to the selected app in focus or the focused app.") var app: String?
    @Option(name: .long, help: "How long the condition may take, in milliseconds.") var timeoutMs = 5_000
    @Option(name: .long, help: "Polling interval in milliseconds.")
    var pollMs = Int(SynchronizationLimits.defaultPollIntervalMilliseconds)
    @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

    mutating func run() async throws {
        let options = self
        var passed = true
        try await runCommand(command: "assert.element", json: json) { environment, output in
            let condition = try elementCondition(
                until: options.until,
                query: options.selector.query(value: options.value),
                text: options.text
            )
            guard let timeout = UInt64(exactly: options.timeoutMs), let poll = UInt64(exactly: options.pollMs) else {
                throw TrailClientError(code: .invalidArgument, message: "Timing values must be zero or greater.")
            }
            let selected = try await selectDevice(explicitDeviceID: options.device, environment: environment, output: output)
            let assertion = try await environment.batch.assertElement(
                selected.deviceID, options.app, condition, timeout, poll
            )
            passed = assertion.passed
            try output.result(
                command: "assert.element",
                json: options.json,
                brief: ElementAssertionBrief(assertion),
                human: synchronizationBriefDescription(
                    assertion.synchronization,
                    label: assertion.passed ? "assertion passed ·" : "assertion failed ·"
                )
            )
        }
        if !passed { throw ExitCode(BatchCommand.notPassedExitCode) }
    }
}

/// `batch passed (id)`, a line per step that ran, then the screen after the last.
func batchBriefDescription(_ result: TrailActionBatchResult) -> String {
    let brief = ActionBatchBrief(result)
    var lines = ["batch \(brief.verdict.rawValue) (\(brief.batchId))"]
    for (offset, step) in brief.steps.enumerated() {
        var line = "\(offset + 1). [\(step.verdict.rawValue)] \(step.title ?? step.summary)"
        if let code = step.code { line += " — \(code)" + (step.message.map { ": \($0)" } ?? "") }
        if step.effectUncertain == true { line += " — may have reached the device; read the screen before retrying" }
        if let note = step.note { line += " — \(note)" }
        lines.append(line)
    }
    if let skipped = brief.skipped { lines.append("\(skipped) step\(skipped == 1 ? "" : "s") not run") }
    if let screen = result.synchronization?.terminalSnapshot {
        lines.append(PerceptionCompactRenderer.text(screen))
    }
    return lines.joined(separator: "\n")
}
