import Foundation
import Synchronization
import Testing
@testable import TrailClient

/// What the device does with the Mac's answers while the person compares the code: nothing is
/// handed back until the Mac allowed AND the person confirmed, in either order.
@Suite("Pairing decision: both sides must say yes")
struct TrailRemotePairingDecisionTests {
    private final class Script: Sendable {
        private let states: Mutex<[TrailRemotePairingOutcome.State]>
        private let error: (any Error)?
        let reads = Mutex(0)

        init(_ states: [TrailRemotePairingOutcome.State], error: (any Error)? = nil) {
            self.states = Mutex(states)
            self.error = error
        }

        func read() async throws -> TrailRemotePairingOutcome {
            reads.withLock { $0 += 1 }
            if let error { throw error }
            let state = states.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
            return TrailRemotePairingOutcome(
                requestID: "r", state: state,
                clientID: state == .allowed ? "c1" : nil,
                certificateDER: state == .allowed ? Data([1]) : nil
            )
        }
    }

    private func wait(_ script: Script, _ confirmation: TrailRemotePairingConfirmation?) async throws
        -> TrailRemotePairingDecision.Allowed {
        try await TrailRemotePairingDecision.wait(
            read: { try await script.read() },
            confirmation: confirmation,
            pollInterval: .milliseconds(5),
            confirmationInterval: .milliseconds(5),
            silenceLimit: 0.05
        )
    }

    @Test("An allow that arrives first is held until the person confirms")
    func allowedThenConfirmed() async throws {
        let confirmation = TrailRemotePairingConfirmation()
        let script = Script([.allowed])
        let task = Task { try await wait(script, confirmation) }
        // The allow is read before the person confirms.
        while script.reads.withLock({ $0 }) < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        confirmation.confirm()
        let allowed = try await task.value
        #expect(allowed.clientID == "c1")
    }

    @Test("A confirmation that arrives first waits for the Mac's allow")
    func confirmedThenAllowed() async throws {
        let confirmation = TrailRemotePairingConfirmation()
        confirmation.confirm()
        let allowed = try await wait(Script([.awaitingReveal, .pending, .pending, .allowed]), confirmation)
        #expect(allowed.certificateDER == Data([1]))
    }

    @Test("Without the person's confirmation an allowed request is never handed back")
    func neverWithoutConfirmation() async throws {
        let confirmation = TrailRemotePairingConfirmation()
        let task = Task { try await wait(Script([.allowed]), confirmation) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("A flow with no comparison (a QR) returns as soon as the Mac allows")
    func noComparison() async throws {
        let allowed = try await wait(Script([.allowed]), nil)
        #expect(allowed.clientID == "c1")
    }

    @Test("Refused and expired end it; an unknown request is terminal, not transient")
    func endings() async throws {
        await #expect(throws: TrailRemotePairingEnd.refused) { _ = try await wait(Script([.pending, .refused]), nil) }
        await #expect(throws: TrailRemotePairingEnd.expired) { _ = try await wait(Script([.expired]), nil) }
        let unknown = TrailClientError(code: .targetNotFound, message: "No pairing request has that ID.")
        let script = Script([.pending], error: unknown)
        await #expect(throws: TrailRemotePairingEnd.expired) { _ = try await wait(script, nil) }
        #expect(script.reads.withLock { $0 } == 1)
    }

    @Test("Transient failures are waited through until the silence limit")
    func transientFailures() async throws {
        let script = Script([.pending], error: TrailClientError(code: .daemonUnavailable, message: "down"))
        await #expect(throws: TrailClientError.self) { _ = try await wait(script, nil) }
        #expect(script.reads.withLock { $0 } > 1)
    }
}
