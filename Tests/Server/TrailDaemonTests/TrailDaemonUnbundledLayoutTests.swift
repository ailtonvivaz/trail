import Foundation
import Testing
import TrailInstallation

@testable import TrailDaemon

/// The layout a tarball or a formula installs: no `.app` bundle, one `libexec/<formula>/` folder
/// that holds the executables and the Runner sources under `runners/`, and a `bin/<command>` link to the command.
/// Phase 0 only proves the code finds its pieces there; the packaging comes later.
@Suite("Unbundled installation layout")
struct TrailDaemonUnbundledLayoutTests {
    private struct Prefix {
        let root: URL
        let libexec: URL
        let command: URL
        let daemon: URL
        let link: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-layout-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            libexec = root
                .appendingPathComponent("libexec", isDirectory: true)
                .appendingPathComponent(TrailProduct.formulaName, isDirectory: true)
            command = libexec.appendingPathComponent(TrailProduct.commandName, isDirectory: false)
            daemon = libexec.appendingPathComponent(TrailProduct.daemonName, isDirectory: false)
            let bin = root.appendingPathComponent("bin", isDirectory: true)
            link = bin.appendingPathComponent(TrailProduct.commandName, isDirectory: false)

            let fileManager = FileManager.default
            for directory in ["runners/ios", "runners/android/Artifacts"] {
                try fileManager.createDirectory(
                    at: libexec.appendingPathComponent(directory, isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
            try fileManager.createDirectory(at: bin, withIntermediateDirectories: true)
            for executable in [command, daemon] {
                try Data("#!/bin/sh\n".utf8).write(to: executable)
                try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            }
            try fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: "../libexec/\(TrailProduct.formulaName)/\(TrailProduct.commandName)")
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test("A client started through bin/<command> finds the traild beside the real executable")
    func daemonResolvesThroughTheLink() throws {
        let prefix = try Prefix()
        defer { prefix.remove() }

        // What `TrailExecutable.current` does with the path the process was invoked by.
        let current = prefix.link.resolvingSymlinksInPath()
        #expect(current.path == prefix.command.path)
        #expect(TrailDaemonExecutable.resolve(configured: nil, clientExecutable: current)?.path == prefix.daemon.path)
        // Handed the link itself, the answer is the same: the link is never the daemon's folder.
        #expect(TrailDaemonExecutable.resolve(configured: nil, clientExecutable: prefix.link)?.path == prefix.daemon.path)
    }

    @Test("Without a bundle the resources folder is the folder of the real executable")
    func resourcesDirectoryIsTheExecutableFolder() throws {
        let prefix = try Prefix()
        defer { prefix.remove() }

        #expect(TrailInstallationLayout.resourcesDirectory(for: prefix.command)?.path == prefix.libexec.path)
        #expect(TrailInstallationLayout.resourcesDirectory(for: prefix.link)?.path == prefix.libexec.path)
        #expect(TrailInstallationLayout.resourcesDirectory(for: nil) == nil)
    }

    @Test("The Runner sources are found under libexec, through the link")
    func runnerSourcesAreFound() throws {
        let prefix = try Prefix()
        defer { prefix.remove() }
        let resources = TrailInstallationLayout.resourcesDirectory(for: prefix.link)

        let ios = TrailDaemonConfiguration.runnerSources(named: "ios", override: nil, resourcesDirectory: resources)
        let android = TrailDaemonConfiguration.runnerSources(named: "android", override: nil, resourcesDirectory: resources)
        #expect(ios.path == prefix.libexec.appendingPathComponent("runners/ios").path)
        #expect(android.path == prefix.libexec.appendingPathComponent("runners/android").path)
    }

    @Test("The packaged Android artifacts come from Artifacts beside the sources, in a shipped build")
    func androidArtifactsAreFound() throws {
        let prefix = try Prefix()
        defer { prefix.remove() }
        let resources = TrailInstallationLayout.resourcesDirectory(for: prefix.link)
        let android = TrailDaemonConfiguration.runnerSources(named: "android", override: nil, resourcesDirectory: resources)

        let artifacts = TrailDaemonConfiguration.androidDevelopmentArtifacts(
            sourceDirectory: android,
            sourceOverride: nil,
            artifactsOverride: nil,
            developmentBuild: false
        )
        #expect(artifacts.path == android.appendingPathComponent("app/build/trail-artifacts").path)
    }
}
