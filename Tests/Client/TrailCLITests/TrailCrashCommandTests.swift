import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail crash CLI")
struct TrailCrashCommandTests {
    static let crash = CrashSummary(
        id: "01JCRASH000000000000000000",
        deviceID: "ios-simulator:fixture",
        applicationID: "com.example.app",
        processName: "Example",
        processID: 42,
        processRole: .application,
        discovery: .live,
        kind: .swiftFatal,
        completeness: .provisional,
        pendingReason: .awaitingSystemReport,
        occurredAt: Date(timeIntervalSince1970: 1_800_000_000),
        exception: nil,
        message: "Fatal error: boom",
        frames: []
    )

    @Test("crash exposes list, show, export and clear")
    func commandSurface() async throws {
        let show = try #require(try await TrailCommand.asyncParseAsRoot(["crash", "show", "01J", "--full", "--wait", "20"]) as? CrashShowCommand)
        #expect(show.full)
        #expect(show.wait == 20)
        #expect(try await TrailCommand.asyncParseAsRoot(["crash", "list", "--all", "--since", "10m"]) is CrashListCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["crash", "export", "01J", "--output", "/tmp"]) is CrashExportCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["crash", "clear", "--yes"]) is CrashClearCommand)
        await #expect(throws: (any Error).self) { _ = try await TrailCommand.asyncParseAsRoot(["crash", "clear"]) }
        await #expect(throws: (any Error).self) { _ = try await TrailCommand.asyncParseAsRoot(["crash", "clear", "01J", "--app", "x", "--yes"]) }
    }

    @Test("--since takes a duration or an ISO 8601 instant")
    func since() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try CrashCommand.since("10m", now: now) == now.addingTimeInterval(-600))
        #expect(try CrashCommand.since("2h", now: now) == now.addingTimeInterval(-7_200))
        #expect(try CrashCommand.since("2027-01-15T08:00:00Z", now: now) == Date(timeIntervalSince1970: 1800000000))
        #expect(throws: TrailClientError.self) { try CrashCommand.since("yesterday", now: now) }
    }

    @Test("crash list sends the filters and prints each crash's own words")
    func list() async throws {
        let output = Mutex("")
        let query = Mutex<CrashListQuery?>(nil)
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            listCrashes: { sent in
                query.withLock { $0 = sent }
                return CrashListResult(crashes: [Self.crash], metadata: .init(protocolVersion: .current, correlationID: "crashes"))
            },
            openSessionHold: { _ in throw unexpected() },
            waitForInterrupt: {},
            writeStandardOutput: { value in output.withLock { $0 += value } },
            writeStandardError: { _ in }
        )
        try await TrailCommand.execute(arguments: ["crash", "list", "--app", "com.example.app", "--all"], environment: environment)
        let sent = try #require(query.withLock { $0 })
        #expect(sent.applicationID == "com.example.app")
        #expect(sent.includeSystem)
        let text = output.withLock { $0 }
        #expect(text.contains("01JCRASH000000000000000000"))
        #expect(text.contains("Fatal error: boom"))
        #expect(text.contains("awaiting_system_report"))
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}
