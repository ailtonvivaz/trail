import ArgumentParser
import Foundation
import TrailClient

/// `trail integrations toolsets`: which groups of tools the agent surface (MCP) offers. The same
/// document as Trail Desktop's Settings › Agents and the MCP's own toolset tools.
struct IntegrationsToolsetsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "toolsets",
        abstract: "Show or change which groups of tools agents get from the Trail MCP server.",
        discussion: """
            'basic' (the loop, devices and apps) is always on. The other groups are off until you \
            enable them: 'trail integrations toolsets set --enable network --enable logs', or \
            'set --only network' to make that the whole list. The setting is the same for every \
            agent and for Trail Desktop, and every session starts with it; an agent can turn on \
            another group for its own session.
            """,
        subcommands: [IntegrationsToolsetsGetCommand.self, IntegrationsToolsetsSetCommand.self],
        defaultSubcommand: IntegrationsToolsetsGetCommand.self
    )
}

struct IntegrationsToolsetsGetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "List the toolsets and which ones are enabled."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        let command = "integrations.toolsets.get"
        try await runCommand(command: command, json: json) { environment, printer in
            let settings = try await environment.toolsets()
            try printer.success(
                command: command,
                payload: ToolsetsReport(settings),
                json: json,
                human: toolsetsLines(settings).joined(separator: "\n")
            )
        }
    }
}

struct IntegrationsToolsetsSetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Enable or disable toolsets (basic is always on).",
        discussion: """
            --enable and --disable change only the toolsets they name and can be repeated. --only \
            replaces the whole list (plus basic) and cannot be combined with them. Toolsets: \
            \(TrailToolset.allCases.map(\.rawValue).joined(separator: ", ")).
            """
    )

    @Option(name: .long, help: "Toolset to turn on. Repeatable.")
    var enable: [String] = []

    @Option(name: .long, help: "Toolset to turn off. Repeatable.")
    var disable: [String] = []

    @Option(name: .long, help: "Make exactly these toolsets (plus basic) the enabled ones. Repeatable.")
    var only: [String] = []

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func validate() throws {
        _ = try ToolsetsChange(enable: enable, disable: disable, only: only)
    }

    mutating func run() async throws {
        let change = try ToolsetsChange(enable: enable, disable: disable, only: only)
        let json = json
        let command = "integrations.toolsets.set"
        try await runCommand(command: command, json: json) { environment, printer in
            let current = try await environment.toolsets()
            let settings = try await environment.setToolsets(change.apply(to: current.enabled))
            try printer.success(
                command: command,
                payload: ToolsetsReport(settings),
                json: json,
                human: (toolsetsLines(settings) + ["", toolsetsReloadNotice]).joined(separator: "\n")
            )
        }
    }
}

let toolsetsReloadNotice =
    "Agents pick this up now in clients that reload the tool list (Claude Code); others on their next session."

/// The validated request of `toolsets set`.
struct ToolsetsChange: Equatable {
    enum Mode: Equatable {
        case adjust(enable: Set<TrailToolset>, disable: Set<TrailToolset>)
        case only(Set<TrailToolset>)
    }

    let mode: Mode

    init(enable: [String], disable: [String], only: [String]) throws {
        if !only.isEmpty, !(enable.isEmpty && disable.isEmpty) {
            throw ValidationError("--only cannot be combined with --enable or --disable.")
        }
        if only.isEmpty, enable.isEmpty, disable.isEmpty {
            throw ValidationError("Name what to change: --enable <id>, --disable <id> or --only <id>.")
        }
        if !only.isEmpty {
            mode = .only(Set(try Self.parse(only)))
            return
        }
        let enabling = Set(try Self.parse(enable))
        let disabling = Set(try Self.parse(disable))
        if disabling.contains(.basic) {
            throw ValidationError("'basic' is always on and cannot be disabled.")
        }
        if let both = enabling.intersection(disabling).sorted(by: { $0.rawValue < $1.rawValue }).first {
            throw ValidationError("'\(both.rawValue)' is in both --enable and --disable.")
        }
        mode = .adjust(enable: enabling, disable: disabling)
    }

    func apply(to current: Set<TrailToolset>) -> Set<TrailToolset> {
        switch mode {
        case .only(let ids): ids.union([.basic])
        case .adjust(let enable, let disable): current.union(enable).subtracting(disable).union([.basic])
        }
    }

    private static func parse(_ ids: [String]) throws -> [TrailToolset] {
        try ids.map { id in
            guard let toolset = TrailToolset(rawValue: id) else {
                throw ValidationError(
                    "Unknown toolset '\(id)'. Toolsets: \(TrailToolset.allCases.map(\.rawValue).joined(separator: ", "))."
                )
            }
            return toolset
        }
    }
}

extension TrailToolset {
    /// The CLI's one-line description (the MCP words its own).
    var summary: String {
        switch self {
        case .basic: "The loop (snapshot, gestures, waits, screenshot), devices and apps. Always on."
        case .device: "Device management, wireless, fold/rotation, permissions, biometrics, region, app erase/export."
        case .inspector: "Accessibility tree, app data, deep links, clipboard."
        case .screenReader: "Screen reader."
        case .locationCamera: "Location, camera and microphone."
        case .network: "Proxy, traffic, flows, conditions, React Native."
        case .logs: "Logs, crashes, performance, state-change waits."
        case .capture: "Video and capture library, scenarios."
        case .advanced: "Daemon, doctor, diagnostics, stream, remote access, simulator services."
        }
    }
}

struct ToolsetsReport: Encodable, Equatable {
    struct Entry: Encodable, Equatable {
        let id: String
        let enabled: Bool
        let fixed: Bool
        let summary: String
    }

    let toolsets: [Entry]

    init(_ settings: TrailToolsetSettings) {
        toolsets = TrailToolset.allCases.map {
            Entry(id: $0.rawValue, enabled: settings.enabled.contains($0), fixed: $0 == .basic, summary: $0.summary)
        }
    }
}

func toolsetsLines(_ settings: TrailToolsetSettings) -> [String] {
    let width = TrailToolset.allCases.map(\.rawValue.count).max() ?? 0
    return TrailToolset.allCases.map {
        let mark = settings.enabled.contains($0) ? "✓" : "–"
        return "\(mark)  \($0.rawValue.padding(toLength: width, withPad: " ", startingAt: 0))  \($0.summary)"
    }
}
