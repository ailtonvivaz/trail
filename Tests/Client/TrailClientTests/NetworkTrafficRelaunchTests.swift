import Foundation
import Synchronization
import Testing
@testable import TrailClient

@Suite("Network traffic relaunch")
struct NetworkTrafficRelaunchTests {
    @Test("Relaunches once, then returns the traffic once it intercepts and is not refuted")
    func intercepts() async throws {
        let relaunches = Mutex(0)
        let result = try await NetworkTrafficRelaunch.run(
            applicationID: "app.one",
            relaunch: { relaunches.withLock { $0 += 1 } },
            readings: { Self.readings([
                state(.reattachRequired),
                state(.intercepting, verified: false),
                state(.intercepting, verified: true),
            ]) },
            state: { Issue.record("No finite read when the observation answers"); return state(.off) },
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )
        #expect(result.lifecycle == .intercepting)
        #expect(result.verified == true)
        #expect(relaunches.withLock { $0 } == 1)
    }

    @Test("A traffic that ends while the app relaunches is an error, not a wait")
    func endedTraffic() async {
        await #expect(throws: TrailClientError.self) {
            try await NetworkTrafficRelaunch.run(
                applicationID: "app.one",
                relaunch: {},
                readings: { Self.readings([state(.reattachRequired), state(.off)]) },
                state: { state(.off) },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
            )
        }
    }

    @Test("A traffic that moved to another application is an error")
    func anotherApplication() async {
        do {
            _ = try await NetworkTrafficRelaunch.run(
                applicationID: "app.one",
                relaunch: {},
                readings: { Self.readings([state(.intercepting, applicationID: "app.two")]) },
                state: { state(.off) },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
            )
            Issue.record("Expected an error")
        } catch let error as TrailClientError {
            #expect(error.code == .applicationContextChanged)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("An app that never attaches times out, retryable, with the last lifecycle")
    func timesOut() async {
        do {
            _ = try await NetworkTrafficRelaunch.run(
                applicationID: "app.one",
                relaunch: {},
                // An observation that says nothing more: only the deadline ends the wait.
                readings: { AsyncThrowingStream { continuation in continuation.yield(state(.reattachRequired)) } },
                state: { state(.reattachRequired) },
                sleep: { _ in }
            )
            Issue.record("Expected a timeout")
        } catch let error as TrailClientError {
            #expect(error.code == .timeout)
            #expect(error.retryable)
            #expect(error.details.contains { $0.key == "lifecycle" && $0.value == "reattach-required" })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Past the deadline, one finite read that finds the traffic attached is the answer")
    func finalRead() async throws {
        let result = try await NetworkTrafficRelaunch.run(
            applicationID: "app.one",
            relaunch: {},
            readings: { AsyncThrowingStream { _ in } },
            state: { state(.intercepting, verified: true) },
            sleep: { _ in }
        )
        #expect(result.lifecycle == .intercepting)
    }

    private static func readings(_ states: [NetworkTrafficState]) -> AsyncThrowingStream<NetworkTrafficState, any Error> {
        AsyncThrowingStream { continuation in
            for state in states { continuation.yield(state) }
        }
    }

    private func state(
        _ lifecycle: NetworkTrafficLifecycle,
        verified: Bool? = nil,
        applicationID: String = "app.one"
    ) -> NetworkTrafficState {
        NetworkTrafficState(
            deviceID: "ios:one",
            lifecycle: lifecycle,
            trafficID: "traffic-1",
            applicationID: applicationID,
            verified: verified,
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr")
        )
    }
}
