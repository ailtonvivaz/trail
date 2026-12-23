import Foundation
import Testing
@testable import TrailRuntime

/// The confirmation lives with the Session, never longer.
@Suite("Session confirmation")
struct SessionConfirmationTests {
    private static let uninstall = ConfirmationRequest(
        effect: .applicationUninstall,
        summary: "Uninstalls com.example.app from this device."
    )
    private static let restart = ConfirmationRequest(
        effect: .deviceRestart,
        scope: .everyCall,
        summary: "Restarts this device."
    )

    private static func uninstalling(_ applicationID: String) -> ConfirmationRequest {
        ConfirmationRequest(
            effect: .applicationUninstall,
            subject: applicationID,
            summary: "Uninstalls \(applicationID) from this device."
        )
    }

    @Test("The refusal is confirmation_required with the effect, scope and summary")
    func refusalCarriesTheRequest() {
        let error = TrailError.confirmationRequired(Self.uninstall)
        #expect(error.code == .confirmationRequired)
        #expect(!error.retryable)
        #expect(error.details.contains(.init(key: "effect", value: "application.uninstall")))
        #expect(error.details.contains(.init(key: "scope", value: "session")))
        #expect(error.details.contains(.init(key: "summary", value: Self.uninstall.summary)))
    }

    @Test("Effects keep their wire value as a plain string")
    func effectIsAPlainString() throws {
        let data = try JSONEncoder().encode(ConfirmableEffect.locationSimulate)
        #expect(String(decoding: data, as: UTF8.self) == "\"location.simulate\"")
        #expect(try JSONDecoder().decode(ConfirmableEffect.self, from: data) == .locationSimulate)
    }

    @Test("Session scope asks until confirmed, then holds for the rest of the Session")
    func sessionScopeHolds() async throws {
        let fixture = try ConfirmationFixture()
        let confirmed = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("hold")
        ) { access in
            await #expect {
                try await access.requireConfirmation(Self.uninstall, confirmed: false)
            } throws: { error in
                (error as? TrailError)?.code == .confirmationRequired
            }
            try await access.requireConfirmation(Self.uninstall, confirmed: true)
            // Confirmed earlier in this Session: no flag needed now.
            try await access.requireConfirmation(Self.uninstall, confirmed: false)
            return await access.confirmedEffects()
        }
        #expect(confirmed == [.applicationUninstall])
        _ = await fixture.runtime.shutdown()
    }

    @Test("Confirming one effect does not confirm another")
    func effectsAreIndependent() async throws {
        let fixture = try ConfirmationFixture()
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("independent")
        ) { access in
            try await access.requireConfirmation(Self.uninstall, confirmed: true)
            await #expect {
                try await access.requireConfirmation(
                    ConfirmationRequest(effect: .clipboardWrite, summary: "Writes the clipboard."),
                    confirmed: false
                )
            } throws: { error in
                (error as? TrailError)?.code == .confirmationRequired
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A yes about one app holds for that app and asks again for another")
    func subjectsAreIndependent() async throws {
        let fixture = try ConfirmationFixture()
        let confirmed = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("subjects")
        ) { access in
            try await access.requireConfirmation(Self.uninstalling("com.example.app"), confirmed: true)
            try await access.requireConfirmation(Self.uninstalling("com.example.app"), confirmed: false)
            await #expect {
                try await access.requireConfirmation(Self.uninstalling("com.example.other"), confirmed: false)
            } throws: { error in
                (error as? TrailError)?.code == .confirmationRequired
            }
            return await access.confirmedEffects()
        }
        #expect(confirmed == [.applicationUninstall])
        _ = await fixture.runtime.shutdown()
    }

    @Test("A new Session asks again")
    func newSessionAsksAgain() async throws {
        let fixture = try ConfirmationFixture()
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("first")
        ) { access in
            try await access.requireConfirmation(Self.uninstall, confirmed: true)
        }
        // The Session ends; the next one is a new generation.
        await fixture.runtime.invalidateSession(
            deviceID: fixture.device.deviceID,
            reason: TrailError(code: .sessionStale, message: "Ended by the test.")
        )
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("second")
        ) { access in
            #expect(await access.confirmedEffects().isEmpty)
            await #expect {
                try await access.requireConfirmation(Self.uninstall, confirmed: false)
            } throws: { error in
                (error as? TrailError)?.code == .confirmationRequired
            }
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("Every-call scope asks every time and remembers nothing")
    func everyCallAlwaysAsks() async throws {
        let fixture = try ConfirmationFixture()
        try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("every-call")
        ) { access in
            try await access.requireConfirmation(Self.restart, confirmed: true)
            await #expect {
                try await access.requireConfirmation(Self.restart, confirmed: false)
            } throws: { error in
                (error as? TrailError)?.code == .confirmationRequired
            }
            #expect(await access.confirmedEffects().isEmpty)
        }
        _ = await fixture.runtime.shutdown()
    }

    @Test("A Session without any confirmation request behaves as before")
    func untouchedSessionIsUnchanged() async throws {
        let fixture = try ConfirmationFixture()
        let effects = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try fixture.owner("plain")
        ) { access in
            _ = try await access.ping()
            return await access.confirmedEffects()
        }
        #expect(effects.isEmpty)
        _ = await fixture.runtime.shutdown()
    }
}

private struct ConfirmationFixture {
    let device: DeviceDescriptor
    let runtime: RuntimeCoordinator

    init() throws {
        device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "confirmation"),
            platform: .android,
            environment: .emulator,
            name: "Confirmation Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-confirmation",
            observedMonotonicNanoseconds: 1
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-confirmation",
            adapters: [ConfirmationAdapter(device: device)]
        )
    }

    func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "confirmation-\(suffix)",
            operation: "session.confirmation",
            correlationID: "correlation-\(suffix)"
        )
    }
}

private struct ConfirmationConnection: DeviceSessionConnection {
    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

private struct ConfirmationAdapter: SessionAdapter {
    let adapterID = "confirmation-adapter"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected confirmation device.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        ConfirmationConnection()
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
