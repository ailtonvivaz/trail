import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSDevice

@Suite("Physical iOS device session binding (device under test, confirmation, expected exits)")
struct IOSDeviceSessionBindingTests {
    private let request = ConfirmationRequest(effect: .applicationUninstall, summary: "Uninstalls com.example.app")

    @Test("Unbound, the policy fails closed: no app under test, nothing confirmable")
    func failsClosedUntilBound() async throws {
        let binding = IOSDeviceSessionBinding()
        let policy = binding.policy(expectedExits: IOSDeviceExpectedExits())
        #expect(await policy.isUnderTest("com.example.app") == false)
        await #expect(throws: TrailError.self) { try await policy.confirm(request) }
    }

    @Test("Bound, the app under test is the Session's selected application")
    func underTestIsTheSelectedApplication() async {
        let binding = IOSDeviceSessionBinding()
        binding.bind(SessionConnectionContext(
            selectedApplicationID: { "com.example.app" },
            requireConfirmation: { _ in }
        ))
        let policy = binding.policy(expectedExits: IOSDeviceExpectedExits())
        #expect(await policy.isUnderTest("com.example.app"))
        #expect(await policy.isUnderTest("com.other.app") == false)
    }

    @Test("Bound, confirmation goes through the Session and its refusal reaches the caller")
    func confirmationGoesThroughTheSession() async throws {
        let asked = Mutex<[ConfirmableEffect]>([])
        let binding = IOSDeviceSessionBinding()
        binding.bind(SessionConnectionContext(
            selectedApplicationID: { nil },
            requireConfirmation: { request in
                asked.withLock { $0.append(request.effect) }
                throw TrailError.confirmationRequired(request)
            }
        ))
        let policy = binding.policy(expectedExits: IOSDeviceExpectedExits())
        do {
            try await policy.confirm(request)
            Issue.record("Expected confirmation_required")
        } catch let error as TrailError {
            #expect(error.code == .confirmationRequired)
        }
        #expect(asked.withLock { $0 } == [.applicationUninstall])
    }

    @Test("willTerminate marks the exit as asked for, for a bounded window")
    func willTerminateMarksTheExit() async {
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let exits = IOSDeviceExpectedExits(now: { clock.withLock { $0 } })
        let policy = IOSDeviceSessionBinding().policy(expectedExits: exits)
        let start = clock.withLock { $0 }
        #expect(exits.covers(applicationID: "com.example.app", at: start) == false)
        await policy.willTerminate("com.example.app")
        #expect(exits.covers(applicationID: "com.example.app", at: start.addingTimeInterval(5)))
        #expect(exits.covers(applicationID: "com.other.app", at: start.addingTimeInterval(5)) == false)
        #expect(exits.covers(applicationID: "com.example.app", at: start.addingTimeInterval(IOSDeviceExpectedExits.window + 1)) == false)
    }
}
