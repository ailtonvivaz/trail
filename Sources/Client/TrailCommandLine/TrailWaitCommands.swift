import ArgumentParser
import TrailClient

struct WaitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait for a screen change, for stability, or for one element, without dispatching input.",
        discussion: """
        Exit status: 0 when the condition held, 2 when the wait timed out or its condition failed \
        (the result is still printed), 1 when the command itself failed.
        """,
        subcommands: [WaitScreenChangeCommand.self, WaitSettledCommand.self, WaitElementCommand.self]
    )
}

struct WaitOptions: ParsableArguments {
    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "App to watch. Defaults to the selected app in focus or the focused app.")
    var app: String?

    @Option(name: .long, help: "Total synchronization deadline in milliseconds.")
    var timeoutMs = Int(SynchronizationLimits.defaultTimeoutMilliseconds)

    @Option(name: .long, help: "Perception polling interval in milliseconds.")
    var pollMs = Int(SynchronizationLimits.defaultPollIntervalMilliseconds)

    @Option(name: .long, help: "Required quiet window for settled completion, in milliseconds.")
    var quietMs = Int(SynchronizationLimits.defaultQuietWindowMilliseconds)

    @Option(
        name: .long,
        help: "What the wait watches: semantic (the accessibility tree), visual (the screen image), or semanticAndVisual."
    )
    var signal = SynchronizationSignal.semantic.rawValue

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false


    func policy(mode: SynchronizationMode) throws -> InputCompletionPolicy {
        guard let timeout = UInt64(exactly: timeoutMs),
              let poll = UInt64(exactly: pollMs),
              let quiet = UInt64(exactly: quietMs)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Synchronization timing values must be zero or greater."
            )
        }
        return try InputCompletionPolicy(
            mode: mode,
            signal: try synchronizationSignal(signal),
            applicationID: app,
            timeoutMilliseconds: timeout,
            pollIntervalMilliseconds: poll,
            quietWindowMilliseconds: quiet
        )
    }
}

struct WaitScreenChangeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "screen-change")
    @OptionGroup var options: WaitOptions

    mutating func run() async throws {
        try waitExit(await runSynchronizationWait(command: "wait.screen-change", mode: .change, options: options))
    }
}

struct WaitSettledCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "settled",
        abstract: "Wait until the screen stays still for the quiet window; an already still screen settles."
    )
    @OptionGroup var options: WaitOptions

    mutating func run() async throws {
        try waitExit(await runSynchronizationWait(command: "wait.settled", mode: .settled, options: options))
    }
}

/// The exit code of a wait whose result is already printed: 0 when the condition held (`changed`,
/// `settled`, `satisfied`), 2 when it did not (`timedOut`, `failed`), so a script tells a wait that
/// ran out from one that held without parsing the output. 1 stays for a command that failed.
func waitExit(_ terminal: SynchronizationTerminal?) throws {
    switch terminal {
    case .changed?, .settled?, .satisfied?, nil: return
    case .timedOut?, .failed?: throw ExitCode(2)
    }
}

@discardableResult
private func runSynchronizationWait(
    command: String,
    mode: SynchronizationMode,
    options: WaitOptions
) async throws -> SynchronizationTerminal? {
    var terminal: SynchronizationTerminal?
    try await runCommand(command: command, json: options.json) { environment, output in
        let policy = try options.policy(mode: mode)
        let selected = try await selectDevice(
            explicitDeviceID: options.device,
            environment: environment,
            output: output
        )
        let result = try await withTrailProgress(
            environment: environment,
            json: options.json,
            stage: "Waiting for change…"
        ) {
            try await environment.waitForSynchronization(
                selected.deviceID,
                options.app,
                policy,
                nil
            )
        }
        let synchronization = result.synchronization
        terminal = synchronization.terminal
        try output.result(
            command: command,
            json: options.json,
            brief: SynchronizationBrief(result),
            human: synchronizationBriefDescription(synchronization, label: "wait")
        )
    }
    return terminal
}


/// `trail wait element <until> [value]`: waits for one element, read where the tap resolves it,
/// with `trail tap`/`trail fill`'s own query (D7).
struct WaitElementCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "element",
        abstract: "Wait until an element appears, disappears, becomes actionable, or has a text.",
        discussion: """
        appears: one target on screen. disappears: none on screen. actionable: on screen, \
        enabled, not moving, nothing on top. has-text: on screen with a value, label or title \
        equal to --text. A timeout reports the last state seen (not found, offscreen, disabled, \
        moving, covered, text mismatch); an ambiguous query fails at once, as a tap would.
        """
    )

    @Argument(help: "appears, disappears, actionable, or has-text.")
    var until: String

    @Argument(help: "Exact accessibility ID or visible text (same as `trail tap`).")
    var value: String?

    @OptionGroup var selector: ElementSelectorOptions

    @Option(name: .long, help: "Text the element must show; only with has-text.")
    var text: String?

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "App to watch. Defaults to the selected app in focus or the focused app.")
    var app: String?

    @Option(name: .long, help: "Total wait deadline in milliseconds.")
    var timeoutMs = Int(SynchronizationLimits.defaultTimeoutMilliseconds)

    @Option(name: .long, help: "Polling interval in milliseconds.")
    var pollMs = Int(SynchronizationLimits.defaultPollIntervalMilliseconds)

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false


    mutating func run() async throws {
        let command = "wait.element"
        let options = self
        var terminal: SynchronizationTerminal?
        try await runCommand(command: command, json: json) { environment, output in
            let condition = try options.condition()
            guard let timeout = UInt64(exactly: options.timeoutMs),
                  let poll = UInt64(exactly: options.pollMs)
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Wait timing values must be zero or greater."
                )
            }
            let selected = try await selectDevice(
                explicitDeviceID: options.device,
                environment: environment,
                output: output
            )
            let result = try await withTrailProgress(
                environment: environment,
                json: options.json,
                stage: "Waiting for the element…"
            ) {
                try await environment.waitForElement(
                    selected.deviceID,
                    options.app,
                    condition,
                    timeout,
                    poll
                )
            }
            terminal = result.synchronization.terminal
            try output.result(
                command: command,
                json: options.json,
                brief: SynchronizationBrief(result),
                human: synchronizationBriefDescription(result.synchronization, label: "element wait")
            )
        }
        try waitExit(terminal)
    }

    func condition() throws -> ElementWaitCondition {
        try elementCondition(until: until, query: selector.query(value: value), text: text)
    }

}

/// `appears|disappears|actionable|has-text` and a query as `trail wait element` and `trail assert element` take them.
func elementCondition(until: String, query: ElementQuery, text: String?) throws -> ElementWaitCondition {
    let normalized = until == "has-text" ? ElementWaitUntil.hasText.rawValue : until
    guard let parsed = ElementWaitUntil(rawValue: normalized) else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "Unknown wait condition '\(until)'. Use appears, disappears, actionable, or has-text.",
            details: [.init(key: "field", value: "until")]
        )
    }
    return try ElementWaitCondition(query: query, until: parsed, text: text)
}
