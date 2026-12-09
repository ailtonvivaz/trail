import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail diagnostics CLI")
struct TrailDiagnosticsCommandTests {
    @Test("export writes into the current folder by default, or where --output says, and lists the sections")
    func export() async throws {
        let output = Mutex("")
        let destinations = Mutex<[String]>([])
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            exportDiagnostics: { destination, _ in
                destinations.withLock { $0.append(destination.path) }
                return DiagnosticsExport(
                    path: destination.appendingPathComponent("trail-diagnostics.zip").path,
                    sizeBytes: 2_048,
                    sections: [
                        .init(name: "logs", status: .collected, detail: "3 files"),
                        .init(name: "doctor", status: .skipped, detail: "The daemon is not running."),
                    ]
                )
            },
            openSessionHold: { _ in throw unexpected() },
            currentDirectory: URL(fileURLWithPath: "/Users/me/work", isDirectory: true),
            waitForInterrupt: {},
            writeStandardOutput: { value in output.withLock { $0 += value } },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(arguments: ["diagnostics", "export"], environment: environment)
        try await TrailCommand.execute(arguments: ["diagnostics", "export", "--output", "support"], environment: environment)

        #expect(destinations.withLock { $0 } == ["/Users/me/work", "/Users/me/work/support"])
        let text = output.withLock { $0 }
        #expect(text.contains("/Users/me/work/trail-diagnostics.zip"))
        #expect(text.contains("  logs: collected (3 files)"))
        #expect(text.contains("  doctor: skipped (The daemon is not running.)"))
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}
