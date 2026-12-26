import Foundation
import Testing

@testable import TrailAgentSetup

/// `TrailAgent.isDetected`: the agent's folder or its command, read from a temporary home.
@Suite("TrailAgent detection")
struct TrailAgentDetectionTests {
    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-detect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func makeExecutable(_ name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    /// The fixed folders (`/opt/homebrew/bin`, `/usr/local/bin`) are the real machine's: a negative
    /// expectation only holds when the agent is not installed there.
    private func installedInFixedFolders(_ agent: TrailAgent) -> Bool {
        ["/opt/homebrew/bin", "/usr/local/bin"].contains {
            FileManager.default.isExecutableFile(atPath: "\($0)/\(agent.binaryName)")
        }
    }

    @Test("the agent's folder detects it, wherever the environment puts the folder")
    func folder() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        #expect(TrailAgent.claudeCode.isDetected(home: home, environment: [:]))

        let custom = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        #expect(TrailAgent.codex.isDetected(home: home, environment: ["CODEX_HOME": custom.path]))
        // `CODEX_HOME` replaces `~/.codex`: a missing custom folder is not rescued by the default one.
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        if !installedInFixedFolders(.codex) {
            #expect(
                !TrailAgent.codex.isDetected(
                    home: home, environment: ["CODEX_HOME": home.appendingPathComponent("missing").path]))
        }
    }

    @Test("a command in PATH or in ~/.local/bin detects the agent")
    func binary() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        if !installedInFixedFolders(.claudeCode) {
            #expect(!TrailAgent.claudeCode.isDetected(home: home, environment: [:]))
        }

        let bin = home.appendingPathComponent("tools/bin")
        try makeExecutable("claude", in: bin)
        #expect(TrailAgent.claudeCode.isDetected(home: home, environment: ["PATH": "/nonexistent:\(bin.path)"]))

        try makeExecutable("codex", in: home.appendingPathComponent(".local/bin"))
        #expect(TrailAgent.codex.isDetected(home: home, environment: [:]))
    }

    @Test("a file that is not executable does not count as the command")
    func notExecutable() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: bin.appendingPathComponent("claude"))
        if !installedInFixedFolders(.claudeCode) {
            #expect(!TrailAgent.claudeCode.isDetected(home: home, environment: ["PATH": bin.path]))
        }
    }
}
