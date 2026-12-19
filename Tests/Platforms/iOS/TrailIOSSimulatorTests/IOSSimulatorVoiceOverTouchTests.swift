import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("Simulator touch with VoiceOver", .timeLimit(.minutes(1)))
struct IOSSimulatorVoiceOverTouchTests {
    @Test("Only iOS 27 and later support touch with VoiceOver", arguments: [
        ("18-6", false), ("26-4", false), ("27-0", true), ("27-2-iPhone19-4", true), ("28-0", true),
    ])
    func runtimeSupport(_ version: String, allowsTouch: Bool) async throws {
        let session = IOSSimulatorSessionConnection(
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "00000000-0000-0000-0000-000000000001"),
            runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-\(version)",
            responseTimeoutNanoseconds: 1_000_000_000,
            releaseReservation: {},
            readVoiceOverEnabledForTouch: {
                throw TrailError(code: .internal, message: "The setting was read before it was needed.")
            }
        )

        #expect(await session.supportsVoiceOverTouch == allowsTouch)
        if allowsTouch { try await session.requireVoiceOverTouchAvailable() }
    }

    @Test("A legacy runtime blocks live and finite touch only while VoiceOver is on")
    func blocksTouchWhileVoiceOverIsEnabled() async throws {
        let id = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "00000000-0000-0000-0000-000000000002")
        let setting = Mutex(false)
        let session = IOSSimulatorSessionConnection(
            deviceID: id,
            runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-18-6",
            responseTimeoutNanoseconds: 1_000_000_000,
            releaseReservation: {},
            readVoiceOverEnabledForTouch: { setting.withLock { $0 } }
        )
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        let pointer = try InteractivePointerEvent(gestureID: "gesture", sequence: 1, phase: .began, point: point)
        let hasTouchError: @Sendable (any Error) -> Bool = { error in
            guard let error = error as? TrailError else { return false }
            return error.code == .inputUnsupported
                && error.details.contains { $0.key == "reason" && $0.value == "ios_simulator_voiceover_touch_unsupported" }
        }

        try await session.requireVoiceOverTouchAvailable()
        setting.withLock { $0 = true }
        await #expect { try await session.performInteractivePointer(pointer) } throws: { hasTouchError($0) }
        let gestures: [PhysicalInputAction] = [
            .tap(point: point), .multiTouch(.tap(point: point, fingers: 2)), .back(bestEffort: true),
        ]
        for action in gestures {
            await #expect {
                try await session.performInput(.init(actionID: "action", action: .physical(action)))
            } throws: { hasTouchError($0) }
        }

        setting.withLock { $0 = false }
        try await session.requireVoiceOverTouchAvailable()
    }
}

@Suite("Simulator accessibility after VoiceOver stops")
struct IOSSimulatorAccessibilityReadTests {
    private static let stale = TrailError(
        code: .capabilityUnavailable,
        message: "No root frame",
        details: [.init(key: "diagnostic", value: "ios_accessibility_root_stale")]
    )

    @Test("Only a successful restoration allows one fresh read", arguments: [true, false])
    func recovery(_ restored: Bool) async throws {
        let reads = Mutex(0)
        let attempts = Mutex(0)
        do {
            let value = try await IOSSimulatorAccessibilityRead.recoveringStaleRoot {
                if reads.withLock({ $0 += 1; return $0 }) == 1 { throw Self.stale }
                return "fresh"
            } restore: {
                attempts.withLock { $0 += 1 }
                return restored
            }
            #expect(restored)
            #expect(value == "fresh")
        } catch let error as TrailError {
            #expect(!restored)
            #expect(error.details == Self.stale.details)
        }
        #expect(reads.withLock { $0 } == (restored ? 2 : 1))
        #expect(attempts.withLock { $0 } == 1)
    }

    @Test("A persistently stale root or another failure stays unavailable", arguments: [true, false])
    func unresolved(_ stale: Bool) async throws {
        let failure = stale ? Self.stale : TrailError(code: .capabilityUnavailable, message: "No inspector")
        let attempts = Mutex(0)
        let reads = Mutex(0)
        do {
            let _: Int = try await IOSSimulatorAccessibilityRead.recoveringStaleRoot {
                reads.withLock { $0 += 1 }
                throw failure
            } restore: {
                attempts.withLock { $0 += 1 }
                return true
            }
            Issue.record("Expected an unavailable tree")
        } catch let error as TrailError {
            #expect(error.details == failure.details)
        }
        #expect(attempts.withLock { $0 } == (stale ? 1 : 0))
        #expect(reads.withLock { $0 } == (stale ? 2 : 1))
    }
}
