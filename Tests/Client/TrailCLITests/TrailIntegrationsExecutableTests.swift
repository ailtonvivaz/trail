import Foundation
import Testing
import TrailInstallation
import TrailMCP

/// How an agent's configuration reads back against the stable path `trail integrations connect` writes, with every file in a temporary folder.
@Suite("Integrations: the stable Trail path")
struct TrailIntegrationsExecutableTests {
    private struct Sandbox {
        let root: URL
        let physical: URL
        let linkDirectory: URL
        let managedLink: URL
        let home: URL

        init(physicalPath: String = "libexec/\(TrailProduct.formulaName)/\(TrailProduct.commandName)") throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-integrations-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            physical = root.appendingPathComponent(physicalPath)
            linkDirectory = root.appendingPathComponent("managed", isDirectory: true)
            managedLink = linkDirectory.appendingPathComponent(TrailProduct.commandName)
            home = root.appendingPathComponent("home", isDirectory: true)
            for directory in [physical.deletingLastPathComponent(), linkDirectory, home] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Data("#!/bin/sh\n".utf8).write(to: physical)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: physical.path)
        }

        func link(at url: URL, to target: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        }

        var commandLink: TrailCommandLink {
            TrailCommandLink(
                home: home,
                environment: [TrailCommandLink.directoryEnvironmentKey: linkDirectory.path],
                development: true,
                executable: physical
            )
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test("an agent configuration reads registered through the link, through the physical path, or by another Trail")
    func agentConfigurationStates() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        try sandbox.link(at: sandbox.managedLink, to: sandbox.physical)
        let another = sandbox.root.appendingPathComponent("another/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: another.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: another)

        let stable = TrailStableExecutable.resolve(
            link: sandbox.commandLink, invoked: sandbox.physical, current: sandbox.physical
        ).path
        #expect(stable == sandbox.managedLink.path)

        func state(registered: String) throws -> TrailMCPRegistration.State {
            let configuration = sandbox.home.appendingPathComponent(".claude.json")
            try JSONSerialization.data(withJSONObject: [
                "mcpServers": ["trail": ["command": registered, "args": ["mcp"]]],
            ]).write(to: configuration)
            return TrailMCPRegistration.state(for: .claudeCode, home: sandbox.home, trailExecutable: stable)
        }
        #expect(try state(registered: sandbox.managedLink.path) == .registered)
        #expect(try state(registered: sandbox.physical.path) == .registered)
        #expect(try state(registered: another.path) == .registeredElsewhere(another.path))
    }
}
