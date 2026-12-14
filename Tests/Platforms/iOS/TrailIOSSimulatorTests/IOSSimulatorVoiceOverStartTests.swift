import Foundation
import Testing

@testable import TrailIOSSimulator

/// The wait for a simulator's VoiceOver to come up after turning it on, on a virtual clock and a
/// fake VoiceOver that follows a scripted timeline (times measured on iOS 27.2).
@Suite("Simulator VoiceOver start", .timeLimit(.minutes(1)))
struct IOSSimulatorVoiceOverStartTests {
    /// A fake VoiceOver on a virtual clock. `enabled(at:)` and `server(at:)` say what the device
    /// answers at a time since the first toggle; a status read and a helper restart cost what they
    /// cost on a device, so the deadline is spent the same way.
    final class FakeVoiceOver {
        let base = ContinuousClock.now
        var elapsed: Duration = .zero
        var enables = 0
        var helperRestarts = 0
        /// When the current helper started; a server that went away leaves it stale.
        var helperStartedAt: Duration = .zero
        var enabled: (Duration) -> Bool = { _ in true }
        var server: (Duration) -> Bool = { _ in true }
        /// A read while the server is not up blocks this long (measured ~1.6 s).
        var slowRead: Duration = .milliseconds(1_600)
        var fastRead: Duration = .milliseconds(20)
        var helperSpawn: Duration = .milliseconds(2_500)
        /// The VoiceOver that answered first goes away at this instant; a helper started before it
        /// stays tied to it and never reaches the next one.
        var firstServerGoneAt: Duration?

        var actions: IOSSimulatorVoiceOverStart.Actions {
            .init(
                enable: { self.enables += 1 },
                restartHelper: {
                    self.helperRestarts += 1
                    self.elapsed += self.helperSpawn
                    self.helperStartedAt = self.elapsed
                },
                status: {
                    let isEnabled = self.enabled(self.elapsed)
                    var answers = isEnabled && self.server(self.elapsed)
                    if let gone = self.firstServerGoneAt, self.elapsed >= gone, self.helperStartedAt < gone {
                        answers = false
                    }
                    self.elapsed += answers ? self.fastRead : self.slowRead
                    return .init(enabled: isEnabled, server: answers, stale: false)
                },
                sleep: { self.elapsed += $0 },
                now: { self.base + self.elapsed }
            )
        }
    }

    @Test("A VoiceOver that answers only after 8 s is started with a single toggle")
    func slowServerStartsWithOneToggle() async throws {
        // Regression: a 5 s window per attempt, then off and on again, restarted VoiceOver before it
        // could answer, so a loaded simulator reported the reader as failing to turn on.
        let device = FakeVoiceOver()
        device.server = { $0 >= .seconds(8) }

        let outcome = try await IOSSimulatorVoiceOverStart().run(device.actions)

        #expect(outcome.started)
        #expect(device.enables == 1)
        #expect(outcome.reenabled == 0)
    }

    @Test("A VoiceOver that turns itself back off is turned on again, never off")
    func selfDisabledIsEnabledAgain() async throws {
        let device = FakeVoiceOver()
        // Off for a while right after the toggle (the previous one going down took it along).
        device.enabled = { $0 < .seconds(5) || $0 >= .seconds(9) }
        device.server = { $0 >= .seconds(12) }

        let outcome = try await IOSSimulatorVoiceOverStart().run(device.actions)

        #expect(outcome.started)
        #expect(device.enables >= 2)
        #expect(outcome.reenabled == device.enables - 1)
    }

    @Test("A server that answers and goes away gets a fresh helper")
    func vanishedServerReplacesHelper() async throws {
        let device = FakeVoiceOver()
        // The previous VoiceOver answers for a moment and goes away at 3 s; the new one is up from
        // 7 s, out of reach of a helper that talked to the previous one.
        device.server = { $0 < .seconds(3) || $0 >= .seconds(7) }
        device.firstServerGoneAt = .seconds(3)

        let outcome = try await IOSSimulatorVoiceOverStart().run(device.actions)

        #expect(outcome.started)
        #expect(device.enables == 1)
        #expect(device.helperRestarts >= 2)
    }

    @Test("A server that answers once and drops within the hold is not a start")
    func briefAnswerIsNotAStart() async throws {
        let device = FakeVoiceOver()
        device.server = { $0 < .seconds(3) }

        let outcome = try await IOSSimulatorVoiceOverStart(deadline: .seconds(10)).run(device.actions)

        #expect(!outcome.started)
        #expect(device.enables == 1)
    }

    @Test("A VoiceOver that never answers gives up at the deadline")
    func neverAnswersGivesUp() async throws {
        let device = FakeVoiceOver()
        device.server = { _ in false }

        let outcome = try await IOSSimulatorVoiceOverStart().run(device.actions)

        #expect(!outcome.started)
        #expect(device.elapsed < .seconds(30) + device.slowRead + device.helperSpawn)
        #expect(outcome.last == .init(enabled: true, server: false, stale: false))
    }
}
