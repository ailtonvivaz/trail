import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@testable import TrailDaemon

/// A platform whose evidence lives behind a Session generation (a physical iPhone): it records what the monitor
/// opens through the passive access, in order.
private final class FakeSessionBoundProvider: CrashEvidenceProvider, Sendable {
    enum Moment: Sendable, Equatable {
        case watched(sessionID: String)
        case refused(sessionID: String)
        case history(sessionID: String)
        case applications(sessionID: String)
        case closed
    }

    let namespace: DeviceNamespace = .iOSSimulator
    var requiresSession: Bool { true }
    let moments: AsyncStream<Moment>
    private let continuation: AsyncStream<Moment>.Continuation
    private let applicationsToReturn: [InstalledApplication]
    private let live = Mutex<AsyncThrowingStream<CrashEvidence, any Error>.Continuation?>(nil)
    private let refusals = Mutex(0)

    init(applications: [InstalledApplication] = []) {
        (moments, continuation) = AsyncStream<Moment>.makeStream(bufferingPolicy: .unbounded)
        applicationsToReturn = applications
    }

    func installedApplications(_ target: CrashWatchTarget) async throws -> [InstalledApplication] {
        continuation.yield(.applications(sessionID: target.session?.sessionID ?? "none"))
        return applicationsToReturn
    }

    func watch(_ target: CrashWatchTarget) async throws -> CrashEvidenceSubscription {
        let refused = refusals.withLock { left in
            defer { left = max(0, left - 1) }
            return left > 0
        }
        if refused {
            continuation.yield(.refused(sessionID: target.session?.sessionID ?? "none"))
            throw TrailError(code: .hostTransportUnavailable, message: "The stream does not open.")
        }
        continuation.yield(.watched(sessionID: target.session?.sessionID ?? "none"))
        let (events, source) = AsyncThrowingStream<CrashEvidence, any Error>.makeStream()
        live.withLock { $0 = source }
        let continuation = continuation
        return CrashEvidenceSubscription(events: events, close: {
            source.finish()
            continuation.yield(.closed)
        })
    }

    /// The next `count` watches do not open.
    func refuseWatches(_ count: Int) {
        refusals.withLock { $0 = count }
    }

    /// The platform's stream breaks under the open watch.
    func breakWatch() {
        live.withLock { $0 }?.finish(throwing: TrailError(code: .hostTransportUnavailable, message: "The stream ended."))
    }

    func history(_ target: CrashWatchTarget) async throws -> [CrashSystemReport] {
        continuation.yield(.history(sessionID: target.session?.sessionID ?? "none"))
        return []
    }
}

private final class LookupCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
}

/// The physical iPhone's crash watch follows Session generations; it never opens a Session.
@Suite("Crash monitor on Session generations", .timeLimit(.minutes(1)))
struct DaemonCrashMonitorPassiveTests {
    private struct Rig {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let clock: FakeRuntimeClock
        let runtime: RuntimeCoordinator
        let provider: FakeSessionBoundProvider
        let monitor: DaemonCrashMonitor
        let lookups: LookupCounter

        static func make(applications: [InstalledApplication] = []) throws -> Rig {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "passive-monitor"),
                platform: .iOS,
                environment: .simulator,
                name: "Device passive-monitor",
                runtime: "Fake",
                observedState: .started,
                bootIdentity: "boot-passive-monitor",
                observedMonotonicNanoseconds: 1
            )
            let adapter = FakeSessionAdapter(devices: [device])
            let clock = FakeRuntimeClock()
            let runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-passive-monitor",
                adapters: [adapter],
                policy: RuntimePolicy(idleRetentionNanoseconds: 10),
                clock: clock,
                idGenerator: FakeIDGenerator()
            )
            let provider = FakeSessionBoundProvider(applications: applications)
            let lookups = LookupCounter()
            let monitor = DaemonCrashMonitor(
                store: try DaemonCrashMonitorTests.temporaryStore(),
                providers: [provider],
                // The daemon's own lookup opens a Session: for a Session-bound platform it must never run.
                applications: { _ in
                    lookups.increment()
                    return []
                },
                graceClock: clock,
                generations: { runtime.sessionGenerations(deviceID: $0) }
            )
            return Rig(
                device: device,
                adapter: adapter,
                clock: clock,
                runtime: runtime,
                provider: provider,
                monitor: monitor,
                lookups: lookups
            )
        }

        func open(_ suffix: String) async throws -> SessionHandle {
            try await runtime.openSession(
                deviceID: device.deviceID,
                owner: SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "monitor-\(suffix)",
                    operation: "monitor.test",
                    correlationID: "correlation-\(suffix)"
                )
            )
        }

        func finish() async {
            await monitor.shutdown()
            _ = await runtime.shutdown()
        }
    }

    @Test("Watching creates no Session; the watch opens on .ready through the passive access, apps included")
    func opensOnReadyWithoutOpeningASession() async throws {
        let app = try InstalledApplication(applicationID: "com.example.app", name: "Example", isSystem: false)
        let rig = try Rig.make(applications: [app])
        var moments = rig.provider.moments.makeAsyncIterator()

        await rig.monitor.watch(rig.device.deviceID)
        #expect(await rig.adapter.createCount() == 0)

        let handle = try await rig.open("ready")
        let sessionID = handle.access.sessionID
        #expect(await moments.next() == .applications(sessionID: sessionID))
        #expect(await moments.next() == .watched(sessionID: sessionID))
        #expect(await moments.next() == .history(sessionID: sessionID))
        #expect(rig.lookups.count == 0)
        #expect(await rig.adapter.createCount() == 1)

        await handle.close()
        await rig.finish()
    }

    @Test("An idle Session retires with the monitor on: the watch closes on .ending and the monitor opens nothing")
    func idleSessionRetiresAndWatchCloses() async throws {
        let rig = try Rig.make()
        var moments = rig.provider.moments.makeAsyncIterator()
        await rig.monitor.watch(rig.device.deviceID)

        let handle = try await rig.open("idle")
        #expect(await moments.next() == .applications(sessionID: handle.access.sessionID))
        #expect(await moments.next() == .watched(sessionID: handle.access.sessionID))
        #expect(await moments.next() == .history(sessionID: handle.access.sessionID))

        await handle.close()
        rig.clock.advance(by: 10)
        await rig.runtime.retireIdleSessions()

        #expect(await moments.next() == .closed)
        #expect(await rig.adapter.createCount() == 1)
        #expect(rig.lookups.count == 0)
        await rig.finish()
    }

    @Test("A new generation reopens the watch and reads the history again")
    func newGenerationReopens() async throws {
        let rig = try Rig.make()
        var moments = rig.provider.moments.makeAsyncIterator()
        await rig.monitor.watch(rig.device.deviceID)

        let first = try await rig.open("first")
        let firstID = first.access.sessionID
        #expect(await moments.next() == .applications(sessionID: firstID))
        #expect(await moments.next() == .watched(sessionID: firstID))
        #expect(await moments.next() == .history(sessionID: firstID))
        await first.close()
        rig.clock.advance(by: 10)
        await rig.runtime.retireIdleSessions()
        #expect(await moments.next() == .closed)

        let second = try await rig.open("second")
        let secondID = second.access.sessionID
        #expect(secondID != firstID)
        #expect(await moments.next() == .applications(sessionID: secondID))
        #expect(await moments.next() == .watched(sessionID: secondID))
        #expect(await moments.next() == .history(sessionID: secondID))
        #expect(rig.lookups.count == 0)

        await second.close()
        await rig.finish()
    }

    @Test("A watch that breaks is opened again on the same generation until it holds, and asks for no Session")
    func brokenWatchReopensOnTheSameGeneration() async throws {
        let rig = try Rig.make()
        var moments = rig.provider.moments.makeAsyncIterator()
        await rig.monitor.watch(rig.device.deviceID)
        let handle = try await rig.open("broken")
        let sessionID = handle.access.sessionID
        #expect(await moments.next() == .applications(sessionID: sessionID))
        #expect(await moments.next() == .watched(sessionID: sessionID))
        #expect(await moments.next() == .history(sessionID: sessionID))

        rig.provider.refuseWatches(1)
        rig.provider.breakWatch()
        #expect(await moments.next() == .closed)
        await rig.clock.advance(toSleepUntil: rig.clock.now() + 1_000_000_000)
        #expect(await moments.next() == .refused(sessionID: sessionID))
        await rig.clock.advance(toSleepUntil: rig.clock.now() + 2_000_000_000)

        #expect(await moments.next() == .watched(sessionID: sessionID))
        #expect(await moments.next() == .history(sessionID: sessionID))

        // It held for a while: the next break waits the shortest time again.
        rig.clock.advance(by: 30_000_000_000)
        rig.provider.breakWatch()
        #expect(await moments.next() == .closed)
        await rig.clock.advance(toSleepUntil: rig.clock.now() + 1_000_000_000)
        #expect(await moments.next() == .watched(sessionID: sessionID))
        #expect(await moments.next() == .history(sessionID: sessionID))
        #expect(await rig.adapter.createCount() == 1)
        #expect(rig.lookups.count == 0)
        await handle.close()
        await rig.finish()
    }

    @Test("A watch that does not open at first is tried again on the same generation")
    func refusedWatchIsTriedAgain() async throws {
        let rig = try Rig.make()
        rig.provider.refuseWatches(1)
        var moments = rig.provider.moments.makeAsyncIterator()
        await rig.monitor.watch(rig.device.deviceID)
        let handle = try await rig.open("refused")
        let sessionID = handle.access.sessionID
        #expect(await moments.next() == .applications(sessionID: sessionID))
        #expect(await moments.next() == .refused(sessionID: sessionID))
        await rig.clock.advance(toSleepUntil: rig.clock.now() + 1_000_000_000)

        #expect(await moments.next() == .watched(sessionID: sessionID))
        #expect(await moments.next() == .history(sessionID: sessionID))
        await handle.close()
        await rig.finish()
    }

    @Test("Unwatching ends the subscription to the generations and closes the open watch")
    func unwatchClosesTheWatch() async throws {
        let rig = try Rig.make()
        var moments = rig.provider.moments.makeAsyncIterator()
        await rig.monitor.watch(rig.device.deviceID)
        let handle = try await rig.open("unwatch")
        #expect(await moments.next() == .applications(sessionID: handle.access.sessionID))
        #expect(await moments.next() == .watched(sessionID: handle.access.sessionID))
        #expect(await moments.next() == .history(sessionID: handle.access.sessionID))

        await rig.monitor.unwatch(rig.device.deviceID)
        #expect(await moments.next() == .closed)
        await handle.close()
        await rig.finish()
    }
}
