import Testing
import TrailRuntime
@testable import TrailDaemon

struct RuntimeLifecycleLogSinkTests {
    @Test("lifecycle severity distinguishes routine, stale, and failed outcomes")
    func severityMapping() throws {
        let routine = try Self.event(
            transition: .leaseAcquired,
            terminal: RuntimeLifecycleTerminal(reason: .leaseAcquired)
        )
        let stale = try Self.event(
            transition: .leaseReleaseStale,
            terminal: RuntimeLifecycleTerminal(
                reason: .staleRelease,
                errorCode: .sessionStale
            )
        )
        let failed = try Self.event(
            transition: .session(from: .creating, to: .vacant),
            terminal: RuntimeLifecycleTerminal(
                reason: .setupFailed,
                errorCode: .runnerUnavailable,
                causeCodes: [.timeout]
            )
        )

        // Taken and given back on every action: never written.
        #expect(RuntimeLifecycleLogSink.level(for: routine) == nil)
        #expect(RuntimeLifecycleLogSink.level(for: stale) == .notice)
        #expect(RuntimeLifecycleLogSink.level(for: failed) == .warning)
    }

    @Test("production fields contain only the Runtime's redacted schema")
    func redactedMetadata() throws {
        let event = try Self.event(
            transition: .session(from: .creating, to: .quarantined),
            terminal: RuntimeLifecycleTerminal(
                reason: .setupFailed,
                errorCode: .runnerBuildFailed,
                causeCodes: [.timeout],
                resourceAbsenceProven: false
            )
        )
        let keys = Set(RuntimeLifecycleLogSink.fields(for: event).keys)

        #expect(keys.isSuperset(of: [
            "transition", "device", "session", "generation", "cid", "reason", "error.code",
            "cause.codes", "absence.proven",
        ]))
        #expect(keys.isDisjoint(with: ["operation", "client_instance_id", "error_message", "error_details"]))
    }

    private static func event(
        transition: RuntimeLifecycleTransition,
        terminal: RuntimeLifecycleTerminal
    ) throws -> RuntimeLifecycleEvent {
        RuntimeLifecycleEvent(
            timestampMonotonicNanoseconds: 10,
            durationNanoseconds: 5,
            daemonBootID: "daemon-test",
            deviceID: try DeviceID(
                namespace: .iOSSimulator,
                nativeIdentifier: "lifecycle-test"
            ),
            sessionID: "session-test",
            generation: 1,
            correlationID: "correlation-test",
            owner: RuntimeLifecycleOwnerContext(ownerID: "owner-test", clientKind: .test),
            leaseID: "lease-test",
            claim: RuntimeLifecycleClaimContext(
                claimID: "claim-test",
                kind: .runnerMaintenance
            ),
            transition: transition,
            terminal: terminal
        )
    }
}
