import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

@Suite("Device catalog observation", .timeLimit(.minutes(1)))
struct DaemonDeviceObservationTests {
    @Test("Only a Session changing phase can ask for a discovery; a lease or a claim cannot")
    func leasesDoNotAskForDiscovery() {
        typealias Source = DaemonDeviceObservationSource
        #expect(Source.mayChangeCatalog(.session(from: .creating, to: .ready)))
        #expect(Source.mayChangeCatalog(.session(from: .ready, to: .retiring)))
        #expect(Source.mayChangeCatalog(.quarantineRecoveryStarted))
        #expect(Source.mayChangeCatalog(.quarantineRecoveryFinished))
        // Every operation takes and releases a lease: these ran a discovery per operation.
        #expect(!Source.mayChangeCatalog(.leaseAcquired))
        #expect(!Source.mayChangeCatalog(.leaseReleased))
        #expect(!Source.mayChangeCatalog(.leaseReleaseStale))
        #expect(!Source.mayChangeCatalog(.claimAcquired))
        #expect(!Source.mayChangeCatalog(.claimReleased))
    }

    @Test("A physical device's route change alone is pushed: a cable pulled leaves only Wi-Fi")
    func routeChangeIsObservable() throws {
        func snapshot(_ transports: [DeviceTransport], active: DeviceTransport) throws -> DeviceDiscoverySnapshot {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01"),
                platform: .android,
                environment: .physical,
                name: "moto g54 5G",
                runtime: "Android 15",
                observedState: .started,
                physicalConnection: PhysicalDeviceConnection(
                    transports: transports,
                    activeTransport: active,
                    hardwareModel: "moto g54 5G"
                ),
                observedMonotonicNanoseconds: 1
            )
            return DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
        }
        typealias Source = DaemonDeviceObservationSource
        let usb = Source.observable(try snapshot([.usb], active: .usb))
        let both = Source.observable(try snapshot([.usb, .network], active: .usb))
        let wifi = Source.observable(try snapshot([.network], active: .network))
        #expect(usb != both)
        #expect(both != wifi)
    }

    @Test("A model name resolved on a later discovery is pushed")
    func modelNameIsObservable() throws {
        let unnamed = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIM"),
            platform: .iOS,
            environment: .simulator,
            name: "My test phone",
            runtime: "iOS 27.2",
            hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
            observedState: .started,
            observedMonotonicNanoseconds: 1
        )
        let named = try unnamed.withModelName("iPhone 17 Pro")
        typealias Source = DaemonDeviceObservationSource
        #expect(
            Source.observable(DeviceDiscoverySnapshot(devices: [unnamed], diagnostics: []))
                != Source.observable(DeviceDiscoverySnapshot(devices: [named], diagnostics: []))
        )
    }

    @Test("A host signal is pushed after one discovery; a burst of signals costs one discovery")
    func burstCostsOneDiscovery() async throws {
        let clock = FakeRuntimeClock()
        let discovery = ScriptedDiscovery(state: .stopped)
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DaemonDeviceObservationSource(
            read: { discovery.read() },
            catalogChanges: DaemonDeviceCatalogChanges { changes },
            signalSink: DaemonSessionObservationSignalSink(downstream: NoopRuntimeLifecycleEventSink()),
            timing: .init(settleNanoseconds: 50_000_000, safetyRereadNanoseconds: 3_600_000_000_000),
            clock: clock
        )

        let subscription = await source.open()
        #expect(subscription.initial.devices.map(\.observedState) == [.stopped])
        #expect(discovery.reads == 1)

        // A boot writes several files in a row: a second signal lands while the settle window is open.
        discovery.set(.started)
        signal.yield()
        await clock.waitForSleep(untilMonotonicNanoseconds: 50_000_000)
        signal.yield()
        clock.advance(to: 50_000_000)

        var iterator = subscription.updates.makeAsyncIterator()
        let pushed = try #require(await iterator.next())
        #expect(pushed.devices.map(\.observedState) == [.started])
        // No second settle sleep was armed: advancing past another window triggers no extra discovery.
        clock.advance(by: 100_000_000)
        #expect(discovery.reads == 2)

        await subscription.close()
        #expect(await iterator.next() == nil)
    }

    @Test("Without signals only the safety interval discovers; an unchanged catalog is not pushed")
    func safetyIntervalOnly() async throws {
        let clock = FakeRuntimeClock()
        let discovery = ScriptedDiscovery(state: .stopped)
        let source = DaemonDeviceObservationSource(
            read: { discovery.read() },
            catalogChanges: .noHostSignals,
            signalSink: DaemonSessionObservationSignalSink(downstream: NoopRuntimeLifecycleEventSink()),
            timing: .init(settleNanoseconds: 0, safetyRereadNanoseconds: 20_000_000),
            clock: clock
        )

        let subscription = await source.open()
        // Fresh observation clocks on every read, same devices: nothing to push.
        await clock.advance(toSleepUntil: 20_000_000)
        await discovery.waitForReads(2)
        await clock.advance(toSleepUntil: 40_000_000)
        await discovery.waitForReads(3)

        discovery.set(.started)
        await clock.advance(toSleepUntil: 60_000_000)

        var iterator = subscription.updates.makeAsyncIterator()
        let pushed = try #require(await iterator.next())
        #expect(pushed.devices.map(\.observedState) == [.started])
        await subscription.close()
    }

    @Test("With neither signals nor the safety interval due, discovery never runs again")
    func noSignalNoDiscovery() async throws {
        let clock = FakeRuntimeClock()
        let discovery = ScriptedDiscovery(state: .stopped)
        let source = DaemonDeviceObservationSource(
            read: { discovery.read() },
            catalogChanges: .noHostSignals,
            signalSink: DaemonSessionObservationSignalSink(downstream: NoopRuntimeLifecycleEventSink()),
            timing: .init(settleNanoseconds: 1_000_000, safetyRereadNanoseconds: 3_600_000_000_000),
            clock: clock
        )

        let subscription = await source.open()
        await clock.waitForSleep(untilMonotonicNanoseconds: 3_600_000_000_000)
        clock.advance(by: 1_000_000_000)
        #expect(discovery.reads == 1)
        await subscription.close()
    }

    @Test("Merged host signals reach the observation from every source")
    func mergedSignals() async throws {
        let (ios, iosSignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (android, androidSignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let merged = DaemonDeviceCatalogChanges.merging([
            DaemonDeviceCatalogChanges { ios },
            DaemonDeviceCatalogChanges { android },
        ]).open()
        var iterator = merged.makeAsyncIterator()
        iosSignal.yield()
        #expect(await iterator.next() != nil)
        androidSignal.yield()
        #expect(await iterator.next() != nil)
        iosSignal.finish()
        androidSignal.finish()
        #expect(await iterator.next() == nil)
    }
}

/// Each read returns the current state with a fresh observation clock, as discovery does.
private final class ScriptedDiscovery: Sendable {
    private struct State {
        var observed: DeviceObservedState
        var reads = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state: Mutex<State>

    init(state: DeviceObservedState) {
        self.state = Mutex(State(observed: state))
    }

    var reads: Int { state.withLock { $0.reads } }

    func set(_ observed: DeviceObservedState) {
        state.withLock { $0.observed = observed }
    }

    func waitForReads(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.reads >= count { return true }
                state.waiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func read() -> DeviceDiscoverySnapshot {
        let (observed, reads, ready) = state.withLock { state -> (DeviceObservedState, Int, [CheckedContinuation<Void, Never>]) in
            state.reads += 1
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var resumed: [CheckedContinuation<Void, Never>] = []
            for waiter in state.waiters {
                if state.reads >= waiter.target {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            state.waiters = remaining
            return (state.observed, state.reads, resumed)
        }
        for continuation in ready { continuation.resume() }
        let device = try! DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "duo"),
            platform: .iOS,
            environment: .simulator,
            name: "iPhone Duo",
            runtime: "iOS Test",
            observedState: observed,
            observedMonotonicNanoseconds: UInt64(reads)
        )
        return DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
    }
}
