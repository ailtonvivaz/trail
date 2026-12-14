import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidShared

/// The one Runner generation per Android device, and what an earlier generation's reservation still refuses.
@Suite("Android Runner generation reservations")
struct AndroidRunnerGenerationStateTests {
    private static func token(ordinal: UInt64) throws -> GenerationToken {
        GenerationToken(
            daemonBootID: "daemon-1",
            deviceID: try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36"),
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: ordinal,
            sessionID: "session-\(ordinal)"
        )
    }

    /// Reserves `token` and attaches a recovery that reports `absenceProven` and records the serial it ran over.
    private static func reserveLeftover(
        _ token: GenerationToken,
        in state: AndroidRunnerGenerationState,
        absenceProven: Bool,
        recoveredOver: SerialRecorder
    ) async throws {
        try await state.reserve(token)
        let attached = await state.attachTeardown(
            { SessionTeardownReport(resourceAbsenceProven: false) },
            recovery: { serial in
                recoveredOver.record(serial)
                return SessionTeardownReport(resourceAbsenceProven: absenceProven)
            },
            for: token
        )
        #expect(attached)
        await state.markTeardownUnproven(token)
    }

    @Test("A leftover reservation whose Runner is proven gone is replaced")
    func provenLeftoverIsReplaced() async throws {
        // A generation quarantined because its teardown could not prove the Runner gone, whose Session then
        // closed when the device changed owner: nothing recovered it, and every later Session was refused.
        let state = AndroidRunnerGenerationState(deviceKind: "Android Emulator")
        let recoveredOver = SerialRecorder()
        let leftover = try Self.token(ordinal: 1)
        try await Self.reserveLeftover(leftover, in: state, absenceProven: true, recoveredOver: recoveredOver)

        let fresh = try Self.token(ordinal: 2)
        try await state.reserve(fresh, recoveringOverSerial: "emulator-5554")

        #expect(recoveredOver.serials == ["emulator-5554"])
        // The new generation owns the device; the leftover can no longer attach to it.
        let noop: AndroidRunnerTeardown = { SessionTeardownReport(resourceAbsenceProven: true) }
        let noopRecovery: AndroidRunnerRecovery = { _ in SessionTeardownReport(resourceAbsenceProven: true) }
        let leftoverAttached = await state.attachTeardown(noop, recovery: noopRecovery, for: leftover)
        let freshAttached = await state.attachTeardown(noop, recovery: noopRecovery, for: fresh)
        #expect(!leftoverAttached)
        #expect(freshAttached)
    }

    @Test("A leftover reservation whose Runner may still run keeps refusing")
    func unprovenLeftoverRefuses() async throws {
        let state = AndroidRunnerGenerationState(deviceKind: "Android Emulator")
        let recoveredOver = SerialRecorder()
        try await Self.reserveLeftover(
            Self.token(ordinal: 1),
            in: state,
            absenceProven: false,
            recoveredOver: recoveredOver
        )

        await #expect(throws: TrailError.self) {
            try await state.reserve(Self.token(ordinal: 2), recoveringOverSerial: "emulator-5554")
        }
        #expect(recoveredOver.serials == ["emulator-5554"])
    }

    @Test("A generation still serving its Session is never recovered from under it")
    func liveGenerationRefuses() async throws {
        let state = AndroidRunnerGenerationState(deviceKind: "Android Emulator")
        let recoveredOver = SerialRecorder()
        let live = try Self.token(ordinal: 1)
        try await state.reserve(live)
        _ = await state.attachTeardown(
            { SessionTeardownReport(resourceAbsenceProven: true) },
            recovery: { serial in
                recoveredOver.record(serial)
                return SessionTeardownReport(resourceAbsenceProven: true)
            },
            for: live
        )

        await #expect(throws: TrailError.self) {
            try await state.reserve(Self.token(ordinal: 2), recoveringOverSerial: "emulator-5554")
        }
        #expect(recoveredOver.serials.isEmpty)
    }

    @Test("A generation still being set up is never recovered from under it")
    func reservationWithoutRecoveryRefuses() async throws {
        let state = AndroidRunnerGenerationState(deviceKind: "Android Emulator")
        try await state.reserve(Self.token(ordinal: 1))

        await #expect(throws: TrailError.self) {
            try await state.reserve(Self.token(ordinal: 2), recoveringOverSerial: "emulator-5554")
        }
    }
}

/// The adb serials a recovery ran over.
private final class SerialRecorder: Sendable {
    private let recorded = Mutex<[String?]>([])

    func record(_ serial: String?) {
        recorded.withLock { $0.append(serial) }
    }

    var serials: [String?] { recorded.withLock { $0 } }
}
