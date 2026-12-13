import Foundation
import Synchronization
import Testing
import TrailClient
import TrailInstallation
@testable import TrailCommandLine

@Suite("Trail cli command link")
struct TrailCLICommandTests {
    private struct Box {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-cli-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        var linkDirectory: URL { root.appendingPathComponent("bin", isDirectory: true) }
        var executable: URL { root.appendingPathComponent("Trail.app/Contents/MacOS/\(TrailProduct.commandName)") }
        var location: URL { linkDirectory.appendingPathComponent(TrailProduct.commandName) }

        init() throws {
            try FileManager.default.createDirectory(
                at: executable.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(at: linkDirectory, withIntermediateDirectories: true)
            try Data().write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        func link(executable override: URL? = nil) -> TrailCommandLink {
            TrailCommandLink(
                home: root,
                environment: [TrailCommandLink.directoryEnvironmentKey: linkDirectory.path, "PATH": "/usr/bin"],
                development: false,
                executable: override ?? executable
            )
        }

        func run(_ arguments: [String], link: TrailCommandLink? = nil) async -> (out: String, err: String, failed: Bool) {
            let output = Mutex("")
            let errors = Mutex("")
            let unexpected = TrailClientError(code: .internal, message: "unexpected")
            let environment = TrailCommandEnvironment(
                variables: [:],
                daemonStatus: { .stopped },
                ensureDaemon: { throw unexpected },
                shutdownDaemon: { throw unexpected },
                devices: { throw unexpected },
                sessions: { throw unexpected },
                probeSession: { _ in throw unexpected },
                openSessionHold: { _ in throw unexpected },
                waitForInterrupt: {},
                writeStandardOutput: { value in output.withLock { $0 += value } },
                writeStandardError: { value in errors.withLock { $0 += value } },
                commandLink: link ?? self.link()
            )
            var failed = false
            do {
                try await TrailCommand.execute(arguments: arguments, environment: environment)
            } catch {
                failed = true
            }
            return (output.withLock { $0 }, errors.withLock { $0 }, failed)
        }

        func envelope(_ text: String) throws -> [String: Any] {
            let data = try #require(text.split(separator: "\n").first.flatMap { $0.data(using: .utf8) })
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    @Test func statusAbsentThenInstalledJSON() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        let before = await box.run(["cli", "status", "--json"])
        #expect(!before.failed)
        let absent = try #require(try box.envelope(before.out)["data"] as? [String: Any])
        #expect(absent["state"] as? String == "absent")
        #expect(absent["directoryOnPath"] as? Bool == false)
        #expect((absent["pathHint"] as? String)?.contains("export PATH") == true)

        let installed = await box.run(["cli", "install", "--json"])
        #expect(!installed.failed)
        let data = try #require(try box.envelope(installed.out)["data"] as? [String: Any])
        #expect(data["state"] as? String == "points_here")
        #expect(data["target"] as? String == box.executable.path)
        #expect(FileManager.default.fileExists(atPath: box.location.path))
    }

    @Test func defaultSubcommandIsStatusAndHumanTextIsEnglish() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        let result = await box.run(["cli"])
        #expect(!result.failed)
        #expect(result.out.contains("State:   not installed"))
        #expect(result.out.contains("Add to your shell profile: export PATH"))
    }

    @Test func installRefusesAnotherLiveTrailUntilReplace() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        let other = box.root.appendingPathComponent("Other/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: other)
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: other)

        let refused = await box.run(["cli", "install", "--json"])
        #expect(refused.failed)
        #expect(try box.envelope(refused.out)["status"] as? String != "success")
        #expect(refused.err.contains("--replace"))
        #expect(box.link().state() == .pointsToAnotherTrail(target: other.path, exists: true))

        let replaced = await box.run(["cli", "install", "--replace", "--json"])
        #expect(!replaced.failed)
        #expect(box.link().state() == .pointsHere)
    }

    @Test func removeOnlyWhatPointsHere() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        try box.link().install()
        let removed = await box.run(["cli", "remove", "--json"])
        #expect(!removed.failed)
        let data = try #require(try box.envelope(removed.out)["data"] as? [String: Any])
        #expect(data["state"] as? String == "absent")

        try Data("mine".utf8).write(to: box.location)
        let refused = await box.run(["cli", "remove"])
        #expect(refused.failed)
        #expect(refused.err.contains("not Trail's"))
        #expect(FileManager.default.fileExists(atPath: box.location.path))
    }

    @Test func installRefusesTranslocatedApp() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        let translocated = box.root.appendingPathComponent(
            "AppTranslocation/X/d/Trail.app/Contents/MacOS/\(TrailProduct.commandName)"
        )
        try FileManager.default.createDirectory(at: translocated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: translocated)
        let result = await box.run(["cli", "install"], link: box.link(executable: translocated))
        #expect(result.failed)
        #expect(result.err.contains("Move Trail to Applications"))
    }

    @Test func installRefusesHomebrewInstall() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        let cellar = box.root.appendingPathComponent("Cellar/\(TrailProduct.formulaName)/1.0/libexec/\(TrailProduct.commandName)")
        try FileManager.default.createDirectory(at: cellar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: cellar)
        let result = await box.run(["cli", "install"], link: box.link(executable: cellar))
        #expect(result.failed)
        #expect(result.err.contains("Homebrew"))
        #expect(box.link().state() == .absent)
    }

    @Test func statusShowsBrokenLinkAndVersion() async throws {
        let box = try Box(); defer { try? FileManager.default.removeItem(at: box.root) }
        let gone = box.root.appendingPathComponent("Gone/Trail.app/Contents/MacOS/\(TrailProduct.commandName)")
        try FileManager.default.createSymbolicLink(at: box.location, withDestinationURL: gone)
        let result = await box.run(["cli", "status", "--json"])
        let data = try #require(try box.envelope(result.out)["data"] as? [String: Any])
        #expect(data["state"] as? String == "points_to_another_trail")
        #expect(data["targetExists"] as? Bool == false)
    }
}
