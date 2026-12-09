import Foundation
import Synchronization
import Testing
import TrailClient
import TrailInstallation

@testable import TrailCommandLine

@Suite("Trail update CLI")
struct TrailUpdateCommandTests {
    /// Mutexes are not copyable, so they live in a class the struct and its closures share.
    private final class Recorder: Sendable {
        let output = Mutex("")
        let requested = Mutex<[URL]>([])
    }

    private struct Harness {
        private let recorder: Recorder
        let environment: TrailCommandEnvironment
        var requestedURLs: [URL] { recorder.requested.withLock { $0 } }

        init(executable: String, installed: String = "0.1.0", latest: String? = "0.1.1", feedError: TrailUpdateFeedError? = nil, minimumSystem: String? = nil, requiresNewerSystem: Bool = false) {
            let recorder = Recorder()
            self.recorder = recorder
            var environment = TrailCommandEnvironment(
                daemonStatus: { .stopped },
                ensureDaemon: { throw unexpected() },
                shutdownDaemon: { throw unexpected() },
                devices: { throw unexpected() },
                sessions: { throw unexpected() },
                probeSession: { _ in throw unexpected() },
                openSessionHold: { _ in throw unexpected() },
                currentDirectory: URL(fileURLWithPath: "/Users/me/work", isDirectory: true),
                waitForInterrupt: {},
                writeStandardOutput: { value in recorder.output.withLock { $0 += value } },
                writeStandardError: { _ in },
                commandLink: TrailCommandLink(
                    home: URL(fileURLWithPath: "/Users/me", isDirectory: true),
                    environment: [:],
                    development: false,
                    executable: URL(fileURLWithPath: executable)
                )
            )
            let installedVersion = TrailProductVersion(installed)
            environment.update = TrailCommandUpdateEnvironment(
                installedVersion: { installedVersion },
                check: { _ in
                    if let feedError { throw feedError }
                    let item = TrailUpdateItem(
                        version: TrailProductVersion(latest ?? installed),
                        downloadURL: URL(string: "https://example.com/Trail.dmg")!,
                        minimumSystemVersion: minimumSystem
                    )
                    return TrailUpdateStatus(installed: installedVersion, latest: item, requiresNewerSystem: requiresNewerSystem)
                },
                requestInstall: { application, _ in recorder.requested.withLock { $0.append(application) } }
            )
            self.environment = environment
        }

        var text: String { recorder.output.withLock { $0 } }
    }

    private static let appExecutable = "/Applications/Trail.app/Contents/MacOS/trail"

    @Test("without --confirm it reports and changes nothing")
    func reportsOnly() async throws {
        let harness = Harness(executable: Self.appExecutable)
        try await TrailCommand.execute(arguments: ["update"], environment: harness.environment)
        #expect(harness.text.contains("Installed: 0.1.0"))
        #expect(harness.text.contains("Latest:    0.1.1"))
        #expect(harness.text.contains("Channel:   app"))
        #expect(harness.text.contains("trail update --confirm"))
        #expect(harness.requestedURLs.isEmpty)
    }

    @Test("--confirm on the app channel asks the enclosing app to install")
    func confirmOpensApp() async throws {
        let harness = Harness(executable: Self.appExecutable)
        try await TrailCommand.execute(arguments: ["update", "--confirm"], environment: harness.environment)
        #expect(harness.requestedURLs.map(\.path) == ["/Applications/Trail.app"])
        #expect(harness.text.contains("Asked Trail to install 0.1.1. It relaunches when the update is ready."))
    }

    @Test("a release that needs a newer macOS is reported, not offered, and the app is not opened")
    func needsNewerSystem() async throws {
        let harness = Harness(executable: Self.appExecutable, minimumSystem: "28.0", requiresNewerSystem: true)
        try await TrailCommand.execute(arguments: ["update", "--confirm"], environment: harness.environment)
        #expect(harness.text.contains("Trail 0.1.1 needs macOS 28.0"))
        #expect(!harness.text.contains("is available"))
        #expect(harness.requestedURLs.isEmpty)
    }

    @Test("--confirm on Homebrew prints the instruction and executes nothing")
    func homebrewInstructionOnly() async throws {
        // `detect` resolves symlinks, and a real cask leaves `Caskroom/trail/<installed version>/Trail.app`
        // pointing at `/Applications/Trail.app` on a developer's Mac. A version that cannot be installed
        // keeps the fake path literal, whatever Homebrew holds on the machine running the test.
        let harness = Harness(executable: "/opt/homebrew/Caskroom/trail/0.0.0-test/Trail.app/Contents/MacOS/trail")
        try await TrailCommand.execute(arguments: ["update", "--confirm"], environment: harness.environment)
        #expect(harness.text.contains("brew upgrade --cask trail"))
        #expect(harness.requestedURLs.isEmpty)
    }

    @Test("--confirm on a standalone install prints the download instruction")
    func standaloneInstructionOnly() async throws {
        let harness = Harness(executable: "/usr/local/bin/trail")
        try await TrailCommand.execute(arguments: ["update", "--confirm"], environment: harness.environment)
        #expect(harness.text.contains("Download the latest release"))
        #expect(harness.requestedURLs.isEmpty)
    }

    @Test("up to date says so and does not open the app")
    func upToDate() async throws {
        let harness = Harness(executable: Self.appExecutable, installed: "0.1.1", latest: "0.1.1")
        try await TrailCommand.execute(arguments: ["update", "--confirm"], environment: harness.environment)
        #expect(harness.text.contains("Trail is up to date."))
        #expect(harness.requestedURLs.isEmpty)
    }

    @Test("--json carries the command name and the report")
    func jsonEnvelope() async throws {
        let harness = Harness(executable: Self.appExecutable)
        try await TrailCommand.execute(arguments: ["update", "--json"], environment: harness.environment)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(harness.text.utf8)) as? [String: Any]
        )
        #expect(object["command"] as? String == "update")
        let data = try #require(object["data"] as? [String: Any])
        #expect(data["updateAvailable"] as? Bool == true)
        #expect(data["channel"] as? String == "app")
        #expect(data["action"] as? String == "none")
        #expect(data["requiresNewerSystem"] as? Bool == false)
    }

    @Test("a feed failure exits non-zero")
    func feedFailure() async {
        let harness = Harness(executable: Self.appExecutable, feedError: .noItems)
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["update"], environment: harness.environment)
        }
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}
