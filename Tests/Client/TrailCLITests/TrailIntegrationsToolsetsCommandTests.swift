import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
import TrailMCP
@testable import TrailCommandLine

@Suite("Trail integrations toolsets CLI")
struct TrailIntegrationsToolsetsCommandTests {
    private func environment(
        output: ToolsetsBox<String>,
        stored: ToolsetsBox<Set<TrailToolset>>
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            toolsets: { TrailToolsetSettings(enabled: stored.withLock { $0 }) },
            setToolsets: { enabled in
                let settings = TrailToolsetSettings(enabled: enabled)
                stored.withLock { $0 = settings.enabled }
                return settings
            },
            openSessionHold: { _ in throw unexpected() },
            currentDirectory: URL(fileURLWithPath: "/Users/me/work", isDirectory: true),
            waitForInterrupt: {},
            writeStandardOutput: { value in output.withLock { $0 += value } },
            writeStandardError: { _ in }
        )
    }

    @Test("get is the default: one line per toolset, basic fixed on")
    func getLists() async throws {
        let output = ToolsetsBox("")
        let env = environment(output: output, stored: ToolsetsBox([.basic, .network]))
        try await TrailCommand.execute(arguments: ["integrations", "toolsets"], environment: env)
        let lines = output.withLock { $0 }.split(separator: "\n").map(String.init)
        #expect(lines.count == TrailToolset.allCases.count)
        #expect(lines.first?.hasPrefix("✓  basic") == true)
        #expect(lines.contains { $0.hasPrefix("✓  network") })
        #expect(lines.contains { $0.hasPrefix("–  logs") })
    }

    @Test("get --json carries the toolsets in the envelope")
    func getJSON() async throws {
        let output = ToolsetsBox("")
        let env = environment(output: output, stored: ToolsetsBox([.basic]))
        try await TrailCommand.execute(arguments: ["integrations", "toolsets", "get", "--json"], environment: env)
        let text = output.withLock { $0 }
        #expect(text.contains("integrations.toolsets.get"))
        #expect(text.contains("\"fixed\""))
    }

    @Test("set --enable and --disable change only what they name and print the reload notice")
    func enableDisable() async throws {
        let output = ToolsetsBox("")
        let stored = ToolsetsBox<Set<TrailToolset>>([.basic, .logs])
        let env = environment(output: output, stored: stored)
        try await TrailCommand.execute(
            arguments: ["integrations", "toolsets", "set", "--enable", "network", "--disable", "logs"],
            environment: env
        )
        #expect(stored.withLock { $0 } == [.basic, .network])
        #expect(output.withLock { $0 }.contains(toolsetsReloadNotice))
    }

    @Test("set --only replaces the list and keeps basic")
    func onlyKeepsBasic() async throws {
        let output = ToolsetsBox("")
        let stored = ToolsetsBox<Set<TrailToolset>>([.basic, .logs])
        let env = environment(output: output, stored: stored)
        try await TrailCommand.execute(
            arguments: ["integrations", "toolsets", "set", "--only", "capture", "--only", "device"],
            environment: env
        )
        #expect(stored.withLock { $0 } == [.basic, .capture, .device])
    }

    @Test("requests are validated: exclusion, basic, unknown ids, empty")
    func validation() throws {
        #expect(throws: ValidationError.self) { try ToolsetsChange(enable: ["logs"], disable: [], only: ["network"]) }
        #expect(throws: ValidationError.self) { try ToolsetsChange(enable: [], disable: ["basic"], only: []) }
        #expect(throws: ValidationError.self) { try ToolsetsChange(enable: ["logs"], disable: ["logs"], only: []) }
        #expect(throws: ValidationError.self) { try ToolsetsChange(enable: [], disable: [], only: []) }
        do {
            _ = try ToolsetsChange(enable: ["nope"], disable: [], only: [])
            Issue.record("unknown id accepted")
        } catch let error as ValidationError {
            #expect("\(error)".contains("screen-reader"))
        }
        let change = try ToolsetsChange(enable: ["logs"], disable: ["network"], only: [])
        #expect(change.apply(to: [.basic, .network]) == [.basic, .logs])
    }

    @Test("the registered MCP command line carries no profile or toolset flag")
    func connectLineHasNoProfile() {
        for agent in TrailAgent.allCases {
            let line = TrailMCPRegistration.manualCommand(for: agent, trailExecutable: "/usr/local/bin/trail")
            #expect(line.hasSuffix("/usr/local/bin/trail mcp"))
            #expect(!line.contains("--profile"))
            #expect(!line.contains("--toolset"))
        }
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}

/// A value the escaping environment closures share across tasks.
private final class ToolsetsBox<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func withLock<Result>(_ body: (inout sending Value) throws -> sending Result) rethrows -> sending Result {
        try mutex.withLock(body)
    }
}
