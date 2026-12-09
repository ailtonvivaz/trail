import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailAppDataCommandTests {
    @Test("app-data sources selects the only device and emits stable JSON")
    func listsSources() async throws {
        let output = Mutex("")
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: {
                DeviceList(
                    devices: [.init(
                        deviceID: "ios-simulator:fixture",
                        reference: "ios-simulator:fixture",
                        platform: .ios,
                        environment: .simulator,
                        name: "Fixture",
                        runtime: "iOS",
                        observedState: .started,
                        bootIdentity: "boot",
                        sessionReadiness: .ready,
                        diagnostic: nil,
                        observedMonotonicNanoseconds: 1
                    )],
                    diagnostics: [],
                    metadata: .init(protocolVersion: .current, correlationID: "devices")
                )
            },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            listAppDataSources: { deviceID, applicationID in
                AppDataSourceList(
                    deviceID: deviceID,
                    sessionID: "session",
                    generation: 1,
                    applicationID: applicationID,
                    sources: [.init(
                        kind: .userDefaults,
                        name: "UserDefaults",
                        sourceID: "Library/Preferences/com.example.app.plist"
                    )],
                    metadata: .init(protocolVersion: .current, correlationID: "app-data")
                )
            },
            openSessionHold: { _ in throw unexpected() },
            waitForInterrupt: {},
            writeStandardOutput: { value in output.withLock { $0 += value } },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(
            arguments: ["app-data", "sources", "--app", "com.example.app", "--json"],
            environment: environment
        )
        #expect(output.withLock { $0 }.contains("Library/Preferences/com.example.app.plist"))
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected App Data CLI test operation.")
}
