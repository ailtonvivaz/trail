import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import TrailRuntimeTestSupport

// MARK: Fakes

private final class FakeBrowser: IOSBonjourBrowsing {
    private let continuation = Mutex<AsyncStream<IOSBonjourBrowserEvent>.Continuation?>(nil)
    let starts = Mutex(0)

    func start() -> AsyncStream<IOSBonjourBrowserEvent> {
        let (stream, continuation) = AsyncStream<IOSBonjourBrowserEvent>.makeStream(bufferingPolicy: .unbounded)
        self.continuation.withLock { $0 = continuation }
        starts.withLock { $0 += 1 }
        return stream
    }

    func stop() {
        continuation.withLock {
            $0?.finish()
            $0 = nil
        }
    }

    var isStarted: Bool { continuation.withLock { $0 != nil } }

    func emit(_ event: IOSBonjourBrowserEvent) {
        continuation.withLock { _ = $0?.yield(event) }
    }
}

private final class FakeResolver: IOSServiceResolving {
    let addresses = Mutex<[String: String]>([:])
    let resolved = Mutex<Int>(0)

    func resolveIPv4(of advertisement: IOSBonjourAdvertisement) async -> String? {
        resolved.withLock { $0 += 1 }
        return addresses.withLock { $0[advertisement.name] }
    }
}

private final class FakeHandle: IOSPresenceHandle {
    let udid: String
    let onEvent: @Sendable (IOSPresenceEvent) -> Void
    let closed = Mutex(false)

    init(udid: String, onEvent: @escaping @Sendable (IOSPresenceEvent) -> Void) {
        self.udid = udid
        self.onEvent = onEvent
    }

    func close() { closed.withLock { $0 = true } }
    var isClosed: Bool { closed.withLock { $0 } }
}

private final class FakeTransport: IOSDirectNetworkTransport {
    struct Endpoint: Equatable { let udid: String; let ip: String; let pairRecord: Data }

    let endpoints = Mutex<[Endpoint]>([])
    let cleared = Mutex<[String]>([])
    let handles = Mutex<[FakeHandle]>([])
    let failOpen = Mutex(false)

    func setEndpoint(udid: String, ip: String, pairRecord: Data) throws {
        endpoints.withLock { $0.append(Endpoint(udid: udid, ip: ip, pairRecord: pairRecord)) }
    }

    func clearEndpoint(udid: String) { cleared.withLock { $0.append(udid) } }

    func openPresence(udid: String, onEvent: @escaping @Sendable (IOSPresenceEvent) -> Void) throws -> any IOSPresenceHandle {
        if failOpen.withLock({ $0 }) { throw IOSDirectNetworkFailure("not on the network") }
        let handle = FakeHandle(udid: udid, onEvent: onEvent)
        handles.withLock { $0.append(handle) }
        return handle
    }

    var opened: Int { handles.withLock { $0.count } }
    func handle(_ index: Int) -> FakeHandle? { handles.withLock { $0.indices.contains(index) ? $0[index] : nil } }
}

private final class FakePairRecords: IOSPairRecordReading {
    let records = Mutex<[String: IOSPairRecord]>([:])
    let reads = Mutex<Int>(0)

    func readPairRecord(udid: String) async throws -> IOSPairRecord? {
        reads.withLock { $0 += 1 }
        return records.withLock { $0[udid] }
    }

    func set(_ udid: String, hostID: String) {
        records.withLock { $0[udid] = IOSPairRecord(data: Data("plist-\(hostID)".utf8), hostID: hostID) }
    }
}

private final class FakeHeartbeatLease: IOSNetworkHeartbeatLease {
    private struct State {
        var heldExternally: Set<String> = []
        var activeHolds: [String: Int] = [:]
        var releases = 0
        var changeContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]
        var releaseHandler: (@Sendable (String) async -> Void)?
    }

    private let state = Mutex(State())

    func setHeldExternally(_ udid: String, _ held: Bool) {
        let continuations = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            if held {
                state.heldExternally.insert(udid)
            } else {
                state.heldExternally.remove(udid)
            }
            return Array(state.changeContinuations.values)
        }
        for c in continuations { c.yield() }
    }

    func requestSurrender(_ udid: String) async {
        let handler = state.withLock { $0.releaseHandler }
        await handler?(udid)
    }

    var activeCount: Int { state.withLock { $0.activeHolds.values.reduce(0, +) } }

    func acquire(udid: String) -> (any IOSNetworkHeartbeatHold)? {
        let granted = state.withLock { state -> Bool in
            guard !state.heldExternally.contains(udid) else { return false }
            state.activeHolds[udid, default: 0] += 1
            return true
        }
        guard granted else { return nil }
        return Hold { [weak self] in
            self?.state.withLock { state in
                let remaining = max(0, (state.activeHolds[udid] ?? 1) - 1)
                if remaining == 0 {
                    state.activeHolds.removeValue(forKey: udid)
                } else {
                    state.activeHolds[udid] = remaining
                }
                state.releases += 1
            }
        }
    }

    func changes() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        state.withLock { $0.changeContinuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.changeContinuations.removeValue(forKey: id) }
        }
        return stream
    }

    func watchReleaseRequests(_ release: @escaping @Sendable (_ udid: String) async -> Void) {
        state.withLock { $0.releaseHandler = release }
    }

    private final class Hold: IOSNetworkHeartbeatHold {
        private let onRelease: Mutex<(@Sendable () -> Void)?>

        init(_ onRelease: @escaping @Sendable () -> Void) {
            self.onRelease = Mutex(onRelease)
        }

        func release() {
            let action = onRelease.withLock { value -> (@Sendable () -> Void)? in
                defer { value = nil }
                return value
            }
            action?()
        }
    }
}

private final class FakePathWatch: IOSLocalNetworkPathWatching {
    private let continuation = Mutex<AsyncStream<IOSLocalNetworkPathVerdict>.Continuation?>(nil)
    let watches = Mutex(0)
    let terminated = Mutex(0)

    func watch() -> AsyncStream<IOSLocalNetworkPathVerdict> {
        let (stream, continuation) = AsyncStream<IOSLocalNetworkPathVerdict>.makeStream(bufferingPolicy: .unbounded)
        self.continuation.withLock { $0 = continuation }
        watches.withLock { $0 += 1 }
        continuation.onTermination = { [self] _ in terminated.withLock { $0 += 1 } }
        return stream
    }

    func emit(_ verdict: IOSLocalNetworkPathVerdict) {
        continuation.withLock { _ = $0?.yield(verdict) }
    }

    var count: Int { watches.withLock { $0 } }
}

private final class Changes: Sendable {
    private let events = Mutex<[String]>([])
    private let deferredEvents = Mutex(0)
    private let accessEvents = Mutex(0)

    func recordAccessChange() {
        accessEvents.withLock { $0 += 1 }
    }

    var accessCount: Int { accessEvents.withLock { $0 } }

    func record(_ udid: String, _ address: String?) {
        events.withLock { $0.append("\(udid)=\(address ?? "gone")") }
    }

    func recordDeferredChange() {
        deferredEvents.withLock { $0 += 1 }
    }

    var all: [String] { events.withLock { $0 } }
    var deferredCount: Int { deferredEvents.withLock { $0 } }
}

private func eventually(_ message: Comment = "", _ condition: () -> Bool) async -> Bool {
    for _ in 0 ..< 250 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

// MARK: Suite

@Suite("IOSNetworkDiscovery", .timeLimit(.minutes(1)))
struct IOSNetworkDiscoveryTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"
    private static let hostID = "8DA9C676-A19B-5D3C-44FD-8E3CF6B2BB6C"

    private struct Rig {
        let browser = FakeBrowser()
        let resolver = FakeResolver()
        let transport = FakeTransport()
        let pairRecords = FakePairRecords()
        let heartbeatLease = FakeHeartbeatLease()
        let pathWatch = FakePathWatch()
        let changes = Changes()
        let discovery: IOSNetworkDiscovery

        init(
            known: [String] = [IOSNetworkDiscoveryTests.phone],
            retryDelay: Duration = .seconds(3600),
            clock: any RuntimeClock = ContinuousRuntimeClock()
        ) {
            self.init(known: known, retryDelay: { _ in retryDelay }, clock: clock)
        }

        init(
            known: [String] = [IOSNetworkDiscoveryTests.phone],
            retryDelay: @escaping @Sendable (Int) -> Duration,
            clock: any RuntimeClock
        ) {
            discovery = IOSNetworkDiscovery(
                transport: transport,
                pairRecords: pairRecords,
                knownUDIDs: { known },
                browser: browser,
                resolver: resolver,
                heartbeatLease: heartbeatLease,
                retryDelay: retryDelay,
                browserRestartDelay: { _ in .milliseconds(10) },
                pathWatcher: pathWatch,
                clock: clock
            )
            pairRecords.set(IOSNetworkDiscoveryTests.phone, hostID: IOSNetworkDiscoveryTests.hostID)
            resolver.addresses.withLock { $0["iPhone"] = "192.168.0.7" }
        }

        func start() async {
            let changes = changes
            await discovery.start(
                onChange: { changes.record($0, $1) },
                onDeferredChange: { changes.recordDeferredChange() },
                onAccessChange: { changes.recordAccessChange() }
            )
        }

        func advertisement(
            name: String = "iPhone", identifier: String = "971DC496-F4A5-48D1-A648-7AFA0FD06B87",
            hostID: String = IOSNetworkDiscoveryTests.hostID
        ) -> IOSBonjourAdvertisement {
            let tag = IOSPairingAuthTag.derive(hostID: hostID, identifier: identifier).base64EncodedString()
            return IOSBonjourAdvertisement(name: name, identifier: identifier, authTags: ["garbage", tag])
        }
    }

    @Test("A matching advertisement registers the endpoint and opens the heartbeat; ALIVE reports the phone with its IP")
    func matchThenAlive() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        #expect(rig.transport.endpoints.withLock { $0 } == [
            .init(udid: Self.phone, ip: "192.168.0.7", pairRecord: Data("plist-\(Self.hostID)".utf8)),
        ])
        // Not present until the phone answers the heartbeat.
        #expect(rig.changes.all.isEmpty)
        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all == ["\(Self.phone)=192.168.0.7"] })
        await rig.discovery.stop()
    }

    @Test("LOST reports the phone gone, clears the endpoint, closes the handle and waits for the advertisement to come back")
    func lostThenReadvertised() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all.count == 1 })

        rig.transport.handle(0)?.onEvent(.lost(reason: "timeout", message: "no Marco"))
        #expect(await eventually { rig.changes.all == ["\(Self.phone)=192.168.0.7", "\(Self.phone)=gone"] })
        #expect(await eventually { rig.transport.handle(0)?.isClosed == true })
        #expect(rig.transport.cleared.withLock { $0 } == [Self.phone])
        #expect(rig.discovery.lastLossReason(of: Self.phone) == "timeout")
        // The next attempt waits (the backoff here is an hour) for the advertisement to change.
        #expect(rig.transport.opened == 1)

        rig.browser.emit(.changed(rig.advertisement(identifier: "94CD2416-573D-4925-AAAE-23F9DAE6E84F")))
        #expect(await eventually { rig.transport.opened == 2 })
        rig.transport.handle(1)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all.count == 3 })
        #expect(rig.discovery.lastLossReason(of: Self.phone) == nil)
        await rig.discovery.stop()
    }

    @Test("While the phone stays advertised a lost heartbeat is retried with backoff; once the advertisement is gone it is not")
    func backoffWhileAdvertised() async {
        let rig = Rig(retryDelay: .milliseconds(30))
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.lost(reason: "sleepy", message: "SleepyTime"))
        #expect(await eventually { rig.transport.opened == 2 })
        // A phone that was never alive is not reported gone.
        #expect(rig.changes.all.isEmpty)

        rig.browser.emit(.removed(name: "iPhone"))
        rig.transport.handle(1)?.onEvent(.lost(reason: "timeout", message: ""))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.transport.opened == 2)
        await rig.discovery.stop()
    }

    private static let second: UInt64 = 1_000_000_000

    @Test("Connections that die young wait longer each time, whatever the phone advertises; a stable one starts over")
    func shortConnectionsBackOff() async {
        let clock = FakeRuntimeClock()
        let rig = Rig(retryDelay: IOSNetworkDiscovery.defaultRetryDelay, clock: clock)
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })

        for (index, wait) in [5, 10, 20, 40, 60, 60].enumerated() {
            rig.transport.handle(index)?.onEvent(.alive(intervalSeconds: 10))
            rig.transport.handle(index)?.onEvent(.lost(reason: "connection", message: ""))
            let due = clock.now() + UInt64(wait) * Self.second
            await clock.waitForSleep(untilMonotonicNanoseconds: due)
            if index > 0 {
                // It comes back on Bonjour at once: the wait stands. The stranger behind it shows the
                // discovery took both in.
                let reads = rig.pairRecords.reads.withLock { $0 }
                rig.browser.emit(.changed(rig.advertisement()))
                rig.browser.emit(.added(rig.advertisement(
                    name: "Other \(index)", identifier: "stranger-\(index)", hostID: "ffffffff-ffff-ffff-ffff-ffffffffffff"
                )))
                #expect(await eventually { rig.pairRecords.reads.withLock { $0 } > reads })
            }
            #expect(rig.transport.opened == index + 1)
            clock.advance(to: due)
            #expect(await eventually { rig.transport.opened == index + 2 })
        }

        rig.transport.handle(6)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all.count == 13 })
        clock.advance(by: 30 * Self.second)
        rig.transport.handle(6)?.onEvent(.lost(reason: "timeout", message: ""))
        await clock.advance(toSleepUntil: clock.now() + 5 * Self.second)
        #expect(await eventually { rig.transport.opened == 8 })
        await rig.discovery.stop()
    }

    @Test("A phone that takes its advertisement away between short connections waits all the same")
    func shortConnectionsSurviveTheAdvertisement() async {
        let clock = FakeRuntimeClock()
        let rig = Rig(retryDelay: IOSNetworkDiscovery.defaultRetryDelay, clock: clock)
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })

        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        rig.transport.handle(0)?.onEvent(.lost(reason: "connection", message: ""))
        await clock.waitForSleep(untilMonotonicNanoseconds: clock.now() + 5 * Self.second)
        // The first one may be a phone that slept and woke up: it is taken at once.
        rig.browser.emit(.removed(name: "iPhone"))
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 2 })

        rig.transport.handle(1)?.onEvent(.alive(intervalSeconds: 10))
        rig.transport.handle(1)?.onEvent(.lost(reason: "connection", message: ""))
        let due = clock.now() + 10 * Self.second
        await clock.waitForSleep(untilMonotonicNanoseconds: due)
        let reads = rig.pairRecords.reads.withLock { $0 }
        rig.browser.emit(.removed(name: "iPhone"))
        rig.browser.emit(.added(rig.advertisement()))
        // The stranger behind it shows the discovery took both in.
        rig.browser.emit(.added(rig.advertisement(
            name: "Other", identifier: "stranger", hostID: "ffffffff-ffff-ffff-ffff-ffffffffffff"
        )))
        #expect(await eventually { rig.pairRecords.reads.withLock { $0 } > reads })
        #expect(rig.transport.opened == 2)

        clock.advance(to: due)
        #expect(await eventually { rig.transport.opened == 3 })
        await rig.discovery.stop()
    }

    @Test("Every reason the library gives is one the log can name; an unknown one is not passed on")
    func lossReasonsAreClosed() {
        for reason in ["timeout", "sleepy", "connection", "refused", "unreachable"] {
            #expect(IOSNetworkLossReason(library: reason).rawValue == reason)
        }
        #expect(IOSNetworkLossReason(library: "Ada's iPhone") == .other)
    }

    @Test("A heartbeat that cannot open backs off and retries; a service that does not resolve is not opened")
    func openFailureAndUnresolved() async {
        let rig = Rig(retryDelay: .milliseconds(30))
        rig.resolver.addresses.withLock { $0["iPhone"] = nil }
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.resolver.resolved.withLock { $0 } >= 2 })
        #expect(rig.transport.opened == 0)
        #expect(rig.discovery.lastLossReason(of: Self.phone) == "unresolved")

        rig.resolver.addresses.withLock { $0["iPhone"] = "192.168.0.7" }
        rig.transport.failOpen.withLock { $0 = true }
        #expect(await eventually { rig.discovery.lastLossReason(of: Self.phone) == "open" })
        rig.transport.failOpen.withLock { $0 = false }
        #expect(await eventually { rig.transport.opened >= 1 })
        await rig.discovery.stop()
    }

    @Test("An advertisement that matches nothing refreshes the pair records once, and a re-paired phone then matches")
    func noMatchRefreshesOnce() async {
        let rig = Rig()
        // The phone was re-paired: the cached HostID is old.
        rig.pairRecords.set(Self.phone, hostID: "00000000-0000-0000-0000-000000000000")
        await rig.start()
        #expect(await eventually { rig.pairRecords.reads.withLock { $0 } == 1 })
        let fresh = "11111111-2222-3333-4444-555555555555"
        rig.pairRecords.set(Self.phone, hostID: fresh)
        let reads = rig.pairRecords.reads.withLock { $0 }

        let advertisement = rig.advertisement(hostID: fresh)
        rig.browser.emit(.added(advertisement))
        #expect(await eventually { rig.transport.opened == 1 })
        #expect(rig.pairRecords.reads.withLock { $0 } == reads + 1)

        // An advertisement of a stranger: one refresh for its identifier, not one per repeat.
        let stranger = rig.advertisement(name: "Other", identifier: "EA3391D0-0AF8-47C6-BF1E-E9004D532627", hostID: "ffffffff-ffff-ffff-ffff-ffffffffffff")
        rig.browser.emit(.added(stranger))
        #expect(await eventually { rig.pairRecords.reads.withLock { $0 } == reads + 2 })
        rig.browser.emit(.changed(stranger))
        rig.browser.emit(.changed(stranger))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.pairRecords.reads.withLock { $0 } == reads + 2)
        #expect(rig.transport.opened == 1)
        await rig.discovery.stop()
    }

    @Test("A candidate that shows up after the advertisement is matched when its record arrives")
    func lateCandidate() async {
        let rig = Rig(known: [])
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.transport.opened == 0)
        await rig.discovery.addCandidates([Self.phone, "not-a-udid"])
        #expect(await eventually { rig.transport.opened == 1 })
        await rig.discovery.stop()
    }

    @Test("Local Network denial is recorded, and cleared when the browser is ready")
    func policyDenied() async {
        let rig = Rig()
        await rig.start()
        #expect(rig.discovery.localNetworkAccess == .unknown)
        rig.browser.emit(.state(.localNetworkDenied))
        #expect(await eventually { rig.discovery.localNetworkAccess == .denied })
        rig.browser.emit(.state(.ready))
        #expect(await eventually { rig.discovery.localNetworkAccess == .available })
        await rig.discovery.stop()
    }

    @Test("A heartbeat lost by timeout opens the path watch (Local Network turned off); a sleepy one does not")
    func timeoutOpensPathWatchSleepyDoesNot() async {
        let rig = Rig(retryDelay: .seconds(30))
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.lost(reason: "sleepy", message: "the device is going to sleep"))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.pathWatch.count == 0)

        rig.browser.emit(.changed(rig.advertisement(identifier: "94CD2416-573D-4925-AAAE-23F9DAE6E84F")))
        #expect(await eventually { rig.transport.opened == 2 })
        rig.transport.handle(1)?.onEvent(.lost(reason: "timeout", message: "no heartbeat from the device in time"))
        #expect(await eventually { rig.pathWatch.count == 1 })
        await rig.discovery.stop()
    }

    @Test("An unreachable heartbeat opens one path watch; denied sets the access, tells the owner and stops the retries")
    func unreachableDeniedSuspendsRetries() async {
        let rig = Rig(retryDelay: .milliseconds(150))
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.lost(reason: "unreachable", message: "No route to host"))
        #expect(await eventually { rig.pathWatch.count == 1 })
        #expect(rig.discovery.lastLossReason(of: Self.phone) == "unreachable")

        rig.pathWatch.emit(.denied)
        #expect(await eventually { rig.discovery.localNetworkAccess == .denied })
        #expect(await eventually { rig.changes.accessCount == 1 })
        // The 150 ms retry that was pending is gone, and no new one is scheduled.
        let opened = rig.transport.opened
        try? await Task.sleep(for: .milliseconds(400))
        #expect(rig.transport.opened == opened)

        // A second unreachable loss does not open a second watch (the denial is per process), nor a retry.
        rig.browser.emit(.changed(rig.advertisement(identifier: "94CD2416-573D-4925-AAAE-23F9DAE6E84F")))
        #expect(await eventually { rig.transport.opened == opened + 1 })
        rig.transport.handle(opened)?.onEvent(.lost(reason: "unreachable", message: "No route to host"))
        try? await Task.sleep(for: .milliseconds(400))
        #expect(rig.pathWatch.count == 1)
        #expect(rig.transport.opened == opened + 1)

        // The browser being ready does not hide the denial the path watch reported.
        rig.browser.emit(.state(.ready))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.discovery.localNetworkAccess == .denied)
        await rig.discovery.stop()
        #expect(await eventually { rig.pathWatch.terminated.withLock { $0 } == 1 })
    }

    @Test("Allowed after a denial sets the access back, closes the watch and reconnects the waiting phone at once")
    func allowedReconnectsAtOnce() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.lost(reason: "unreachable", message: "No route to host"))
        #expect(await eventually { rig.pathWatch.count == 1 })
        rig.pathWatch.emit(.denied)
        #expect(await eventually { rig.discovery.localNetworkAccess == .denied })
        // The retry delay here is an hour: only the grant can reconnect.
        #expect(rig.transport.opened == 1)

        rig.pathWatch.emit(.allowed)
        #expect(await eventually { rig.transport.opened == 2 })
        #expect(rig.discovery.localNetworkAccess == .available)
        #expect(await eventually { rig.changes.accessCount == 2 })
        #expect(await eventually { rig.pathWatch.terminated.withLock { $0 } == 1 })
        rig.transport.handle(1)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all == ["\(Self.phone)=192.168.0.7"] })
        await rig.discovery.stop()
    }

    @Test("Allowed with no denial seen only closes the watch: the normal backoff goes on")
    func allowedWithoutDenialDoesNotReconnect() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.lost(reason: "unreachable", message: "No route to host"))
        #expect(await eventually { rig.pathWatch.count == 1 })
        rig.pathWatch.emit(.allowed)
        #expect(await eventually { rig.pathWatch.terminated.withLock { $0 } == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.transport.opened == 1)
        #expect(rig.discovery.localNetworkAccess == .unknown)
        await rig.discovery.stop()
    }

    @Test("A browser denied from the start opens the path watch; the grant restarts the browse")
    func browserDeniedRestartsOnGrant() async {
        let rig = Rig()
        await rig.start()
        #expect(await eventually { rig.browser.starts.withLock { $0 } == 1 })
        rig.browser.emit(.state(.localNetworkDenied))
        #expect(await eventually { rig.discovery.localNetworkAccess == .denied })
        #expect(await eventually { rig.pathWatch.count == 1 })

        // A first `allowed` before the watch saw the denial is not a grant: no restart (it would loop).
        rig.pathWatch.emit(.allowed)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.browser.starts.withLock { $0 } == 1)
        #expect(rig.discovery.localNetworkAccess == .denied)

        rig.pathWatch.emit(.denied)
        rig.pathWatch.emit(.allowed)
        #expect(await eventually { rig.discovery.localNetworkAccess == .available })
        #expect(await eventually { rig.browser.starts.withLock { $0 } == 2 && rig.browser.isStarted })
        await rig.discovery.stop()
    }

    @Test("A browser that fails for good is replaced, and what it already found stays")
    func browserTerminatedRestarts() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.browser.emit(.state(.terminated("POSIX 50")))
        #expect(await eventually { rig.browser.starts.withLock { $0 } == 2 && rig.browser.isStarted })
        #expect(rig.transport.handle(0)?.isClosed == false)
        await rig.discovery.stop()
    }

    @Test("stop closes every heartbeat and clears the endpoints")
    func stopClosesEverything() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all.count == 1 })
        await rig.discovery.stop()
        #expect(await eventually { rig.transport.handle(0)?.isClosed == true })
        #expect(rig.transport.cleared.withLock { $0 } == [Self.phone])
        // Nothing is reported after the stop.
        rig.transport.handle(0)?.onEvent(.lost(reason: "connection", message: ""))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.changes.all.count == 1)
    }

    @Test("Without the user's Wi-Fi gesture the monitor never browses Bonjour; the gesture starts it with the phones usbmuxd lists")
    func monitorWaitsForTheLocalNetworkIntent() async throws {
        let server = try FakeUSBMuxdServer(devices: [.network(2, Self.phone)])
        defer { server.stop() }
        let rig = Rig(known: [Self.phone])
        let intent = LocalNetworkIntent()
        let monitor = IOSDevicePresenceMonitor(
            client: USBMuxdClient(socketPath: server.path),
            reconnectDelay: .milliseconds(20),
            discovery: rig.discovery,
            localNetwork: intent
        )
        defer { monitor.stop() }

        #expect(try await monitor.currentDevices().isEmpty)
        _ = monitor.changes()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.browser.starts.withLock { $0 } == 0, "no browse, so no Local Network prompt")

        intent.grant()
        #expect(await eventually { rig.browser.isStarted })
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 }, "the usbmuxd candidate is offered after the gesture")
    }

    @Test("The monitor publishes the direct presence, ignores usbmuxd's Network entry and offers it as a candidate")
    func monitorPublishesDirectPresence() async throws {
        let server = try FakeUSBMuxdServer(devices: [.network(2, Self.phone)])
        defer { server.stop() }
        let rig = Rig(known: [])
        let monitor = IOSDevicePresenceMonitor(
            client: USBMuxdClient(socketPath: server.path),
            reconnectDelay: .milliseconds(20),
            discovery: rig.discovery,
            localNetwork: LocalNetworkIntent(isGranted: true)
        )
        defer { monitor.stop() }

        // usbmuxd lists the phone only over the network: not present, but a candidate.
        #expect(try await monitor.currentDevices().isEmpty)
        var signals = monitor.changes().makeAsyncIterator()
        #expect(await eventually { rig.browser.isStarted })
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        _ = await signals.next()
        let present = try await monitor.currentDevices()
        #expect(present.map(\.transports) == [[.network]])
        #expect(present.first?.networkAddress == "192.168.0.7")
        let generation = present.first?.attachGeneration

        rig.transport.handle(0)?.onEvent(.lost(reason: "refused", message: ""))
        _ = await signals.next()
        #expect(try await monitor.currentDevices().isEmpty)

        rig.browser.emit(.changed(rig.advertisement(identifier: "94CD2416-573D-4925-AAAE-23F9DAE6E84F")))
        #expect(await eventually { rig.transport.opened == 2 })
        rig.transport.handle(1)?.onEvent(.alive(intervalSeconds: 10))
        _ = await signals.next()
        let again = try await monitor.currentDevices()
        #expect(again.count == 1)
        #expect(again.first?.attachGeneration != generation)

        monitor.stop()
        #expect(await eventually { rig.transport.handle(1)?.isClosed == true })
    }

    @Test("When another Trail holds the heartbeat lease, Bonjour stays passive and wakes once the lease frees")
    func deferredUntilLeaseFrees() async {
        let rig = Rig()
        rig.heartbeatLease.setHeldExternally(Self.phone, true)
        await rig.start()

        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.discovery.deferredUDIDs == [Self.phone] })
        #expect(rig.transport.opened == 0)
        #expect(rig.resolver.resolved.withLock { $0 } == 0)
        #expect(rig.changes.deferredCount == 1)

        // The other Trail lets go: the change stream wakes the deferred advertisement and opens the heartbeat.
        rig.heartbeatLease.setHeldExternally(Self.phone, false)
        #expect(await eventually { rig.transport.opened == 1 })
        #expect(rig.discovery.deferredUDIDs.isEmpty)
        #expect(rig.heartbeatLease.activeCount == 1)
        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all == ["\(Self.phone)=192.168.0.7"] })

        await rig.discovery.stop()
        #expect(await eventually { rig.heartbeatLease.activeCount == 0 })
    }

    @Test("Surrendering a Wi-Fi heartbeat closes it, releases the lease and stays deferred while advertised")
    func surrenderClosesAndStaysDeferred() async {
        let rig = Rig()
        await rig.start()
        rig.browser.emit(.added(rig.advertisement()))
        #expect(await eventually { rig.transport.opened == 1 })
        rig.transport.handle(0)?.onEvent(.alive(intervalSeconds: 10))
        #expect(await eventually { rig.changes.all == ["\(Self.phone)=192.168.0.7"] })
        #expect(rig.heartbeatLease.activeCount == 1)

        // Another Trail requests Take Over: this daemon closes the heartbeat, frees the lease and defers.
        rig.heartbeatLease.setHeldExternally(Self.phone, true)
        await rig.heartbeatLease.requestSurrender(Self.phone)
        #expect(await eventually { rig.transport.handle(0)?.isClosed == true && rig.heartbeatLease.activeCount == 0 })
        #expect(rig.changes.all == ["\(Self.phone)=192.168.0.7", "\(Self.phone)=gone"])
        #expect(rig.discovery.deferredUDIDs == [Self.phone])

        // Removing the Bonjour advertisement clears the deferred state too.
        rig.browser.emit(.removed(name: "iPhone"))
        #expect(await eventually { rig.discovery.deferredUDIDs.isEmpty })
        await rig.discovery.stop()
    }
}
