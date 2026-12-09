import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail quit-settings CLI")
struct TrailQuitSettingsCommandTests {
    @Test("no option reads; options change only what they name")
    func readsAndChanges() async throws {
        let output = Mutex("")
        let changes = Mutex<[String]>([])
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            quitSettings: { .default },
            changeQuitSettings: { keep, devices in
                changes.withLock { $0.append("\(keep.map(String.init) ?? "nil") \(devices?.rawValue ?? "nil")") }
                return TrailQuitSettings(keepInMenuBar: keep ?? true, devicesOnQuit: devices ?? .ask)
            },
            openSessionHold: { _ in throw unexpected() },
            currentDirectory: URL(fileURLWithPath: "/Users/me/work", isDirectory: true),
            waitForInterrupt: {},
            writeStandardOutput: { value in output.withLock { $0 += value } },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(arguments: ["quit-settings"], environment: environment)
        #expect(output.withLock { $0 }.contains("Keep in menu bar: on"))
        #expect(changes.withLock { $0 }.isEmpty)

        try await TrailCommand.execute(
            arguments: ["quit-settings", "--keep-in-menu-bar", "off", "--devices-on-quit", "shutDown"],
            environment: environment
        )
        #expect(changes.withLock { $0 } == ["false shutDown"])
        let text = output.withLock { $0 }
        #expect(text.contains("Keep in menu bar: off"))
        #expect(text.contains("Devices on quit: shutDown"))
    }
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}
