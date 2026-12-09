import Foundation
import Synchronization
import Testing
import TrailAndroidEmulatorControl
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Session Emulator connection")
struct AndroidEmulatorSessionEmulatorConnectionTests {
    private static let endpoint = AndroidEmulatorControlEndpoint(
        processID: 1, avdName: "Nowhere", port: 1, token: "t", avdDirectory: nil, arguments: [])

    @Test("Opens once on first use and every consumer shares it")
    func opensOnce() async throws {
        let opened = Mutex(0)
        let owner = AndroidEmulatorSessionEmulatorConnection {
            opened.withLock { $0 += 1 }
            return try AndroidEmulatorConnection(endpoint: Self.endpoint)
        }
        #expect(opened.withLock { $0 } == 0, "Nothing connects until a consumer asks.")
        let first = try owner.connection()
        let second = try owner.connection()
        #expect(first === second)
        #expect(opened.withLock { $0 } == 1)
        await owner.close()
    }

    @Test("A failed open is retried by the next consumer; close ends later use")
    func failureNotCachedAndClose() async throws {
        let attempts = Mutex(0)
        let owner = AndroidEmulatorSessionEmulatorConnection {
            let attempt = attempts.withLock { value -> Int in
                value += 1
                return value
            }
            if attempt == 1 { throw TrailError(code: .capabilityUnavailable, message: "no endpoint yet") }
            return try AndroidEmulatorConnection(endpoint: Self.endpoint)
        }
        #expect(throws: TrailError.self) { _ = try owner.connection() }
        _ = try owner.connection()
        await owner.close()
        await owner.close()
        #expect(throws: TrailError.self) { _ = try owner.connection() }
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test("An Emulator Trail did not start (no token) cannot be opened")
    func noToken() {
        let owner = AndroidEmulatorSessionEmulatorConnection {
            try AndroidEmulatorConnection(endpoint: AndroidEmulatorControlEndpoint(
                processID: 1, avdName: "Studio", port: 8554, token: nil, avdDirectory: nil, arguments: []))
        }
        do {
            _ = try owner.connection()
            Issue.record("expected capability_unavailable")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.value == "emulator_control_token_unavailable" })
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test("A generation publishes its connection for the Tools and withdraws it at teardown")
    func registryFollowsTheGeneration() async throws {
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
        let token = GenerationToken(
            daemonBootID: "daemon-registry",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 7,
            sessionID: "session-registry"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5554",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: LockedADBExecutor()),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000
        )
        let registry = AndroidEmulatorSessionConnections()
        let owner = AndroidEmulatorSessionEmulatorConnection { try AndroidEmulatorConnection(endpoint: Self.endpoint) }
        #expect(await cleanup.attachEmulatorConnection(owner, registry: registry, token: token))
        #expect(registry.connection(deviceID: deviceID, generation: 7) === owner)
        #expect(registry.connection(deviceID: deviceID, generation: 6) == nil)
        _ = await cleanup.run()
        #expect(registry.connection(deviceID: deviceID, generation: 7) == nil)
        #expect(throws: TrailError.self) { _ = try owner.connection() }
    }
}
