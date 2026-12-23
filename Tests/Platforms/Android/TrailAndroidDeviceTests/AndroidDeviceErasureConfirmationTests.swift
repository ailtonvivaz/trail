import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

@Suite("Android physical device: erasing app data needs the person's yes")
struct AndroidDeviceErasureConfirmationTests {
    static let applicationID = "com.example.app"

    @Test("Without a bound Session, erasing refuses and nothing reaches the device")
    func unboundRefuses() async throws {
        let shell = DeviceShell()
        let connection = try makeConnection(shell: shell)

        for erase in Self.erasures {
            let error = await #expect(throws: TrailError.self) { try await erase(connection) }
            #expect(error?.code == .confirmationRequired)
        }
        #expect(await Self.erasingCommands(shell).isEmpty)
    }

    @Test("Each erase asks the Session with its effect and its app; a refusal leaves the device untouched")
    func asksTheSession() async throws {
        let shell = DeviceShell()
        let connection = try makeConnection(shell: shell)
        let asked = Mutex<[ConfirmationRequest]>([])
        connection.bindSession(SessionConnectionContext(
            selectedApplicationID: { nil },
            requireConfirmation: { request in
                asked.withLock { $0.append(request) }
                throw TrailError.confirmationRequired(request)
            }
        ))

        for erase in Self.erasures {
            await #expect(throws: TrailError.self) { try await erase(connection) }
        }
        let requests = asked.withLock { $0 }
        #expect(requests.map(\.effect) == [.applicationUninstall, .applicationReset, .applicationReset])
        #expect(requests.map(\.subject) == [Self.applicationID, Self.applicationID, Self.applicationID])
        #expect(await Self.erasingCommands(shell).isEmpty)
    }

    @Test("Once the Session confirmed, clearing data goes on to the device")
    func confirmedRuns() async throws {
        let shell = DeviceShell()
        let connection = try makeConnection(shell: shell)
        connection.bindSession(SessionConnectionContext(selectedApplicationID: { nil }, requireConfirmation: { _ in }))

        do {
            try await connection.clearApplicationData(Self.applicationID)
        } catch let error as TrailError {
            // The fake shell does not answer the app commands; only a confirmation refusal is wrong here.
            #expect(error.code != .confirmationRequired)
        }
        #expect(await !Self.erasingCommands(shell).isEmpty)
    }

    static let erasures: [@Sendable (AndroidDeviceSessionConnection) async throws -> Void] = [
        { try await $0.uninstallApplication(applicationID) },
        { try await $0.resetApplication(applicationID) },
        { try await $0.clearApplicationData(applicationID) },
    ]

    /// The commands sent to the device that name the application.
    static func erasingCommands(_ shell: DeviceShell) async -> [[String]] {
        await shell.commandLog.filter { $0.joined(separator: " ").contains(applicationID) }
    }
}
