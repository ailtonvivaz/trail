import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// Whether the Local Network permission lets the browser see the network.
public enum IOSLocalNetworkAccess: Sendable, Equatable {
    /// The browser did not report yet.
    case unknown
    case available
    case denied
}

/// Why a phone's heartbeat ended or never started, as the log says it. The first five are the
/// library's (`presence.rs`); the next three are this side's, before the library had a heartbeat.
enum IOSNetworkLossReason: String, CaseIterable {
    case timeout
    case sleepy
    case connection
    case refused
    case unreachable
    case unresolved
    case endpoint
    case open
    /// A reason this build does not know.
    case other

    init(library reason: String) {
        self = IOSNetworkLossReason(rawValue: reason) ?? .other
    }
}

/// Finds paired iPhones on the network without usbmuxd and keeps each one's heartbeat (design: iphone-direct-wifi).
///
/// A Bonjour `_apple-mobdev2._tcp` advertisement is matched to a candidate phone by its `authTag` (the pair record's
/// `HostID`, read from usbmuxd on demand); a match registers the phone's IP with the library and opens its heartbeat.
/// The heartbeat is the presence: ALIVE reports the phone on the network with its IP, LOST reports it gone and the
/// discovery tries again while the phone is still advertised (bounded backoff; a phone asleep answers `SleepyTime`).
/// A connection that dies young counts as a failure: only one that lasted `stableConnection` starts the backoff over.
/// Bonjour never says a phone left in time, so an advertisement that disappears does not end an alive phone.
///
/// Threading: the actor serialises everything. Browser events and heartbeat events arrive on streams (order kept);
/// closing a heartbeat blocks up to 5 s, so it runs on a global queue, never inside a callback and never on the actor.
public actor IOSNetworkDiscovery {
    private static let logger = TrailLogger(.ios, "device-network-discovery")

    /// 5 s, 10 s, 20 s, 40 s, then 60 s while the phone stays advertised.
    public static let defaultRetryDelay: @Sendable (_ failures: Int) -> Duration = { failures in
        .seconds(min(60, 5 << min(max(failures - 1, 0), 4)))
    }

    /// How long a heartbeat has to live to count as a good one.
    public static let defaultStableConnection: Duration = .seconds(30)
    /// Short connections in a row after which a new advertisement no longer jumps the wait: one may be a phone
    /// that fell asleep and woke up, more is a phone that comes and goes.
    private static let shortConnectionsBeforeWaiting = 2

    private enum Phase {
        case connecting
        case alive
        case waiting
        /// Advertised on Bonjour, but another Trail on this Mac holds the device: no heartbeat opened.
        case deferred
    }

    private struct Device {
        var token: UInt64
        var phase: Phase
        var advertisement: String
        /// Failed tries and short connections since the last stable one.
        var failures: Int
        /// Connections in a row that came up and died before they were stable.
        var shortConnections = 0
        /// When the phone answered the heartbeat, on the discovery's clock; nil before it did.
        var aliveSince: UInt64?
        var lease: (any IOSNetworkHeartbeatHold)?
        var handle: (any IOSPresenceHandle)?
        var events: AsyncStream<IOSPresenceEvent>.Continuation?
        var consumer: Task<Void, Never>?
        var retry: Task<Void, Never>?
    }

    private let transport: any IOSDirectNetworkTransport
    private let pairRecords: any IOSPairRecordReading
    private let knownUDIDs: @Sendable () async -> [String]
    /// More UDIDs paired with this Mac (CoreDevice, costs a process run): asked only when an advertisement matched
    /// no candidate, never at start.
    private let pairedUDIDs: @Sendable () async -> [String]
    private let browser: any IOSBonjourBrowsing
    private let resolver: any IOSServiceResolving
    private let heartbeatLease: any IOSNetworkHeartbeatLease
    private let retryDelay: @Sendable (Int) -> Duration
    private let browserRestartDelay: @Sendable (Int) -> Duration
    private let pathWatcher: any IOSLocalNetworkPathWatching
    private let stableConnection: Duration
    private let clock: any RuntimeClock

    private var running = false
    private var onChange: (@Sendable (_ udid: String, _ address: String?) -> Void)?
    private var onDeferredChange: (@Sendable () -> Void)?
    private var onAccessChange: (@Sendable () -> Void)?
    /// The one path watch (the denial is per process): open while a heartbeat failed as unreachable and the
    /// permission has not been shown granted again.
    private var pathWatch: Task<Void, Never>?
    /// The path watch said denied and has not said allowed since; the browser's `.ready` must not hide it.
    private var pathDenied = false
    /// The browser reported the Local Network denied; it is restarted when the path watch sees the grant.
    private var browserDenied = false
    private var browsing: Task<Void, Never>?
    private var leaseWatch: Task<Void, Never>?
    /// Restarts of a browser that failed for good, for the backoff (reset when one becomes ready).
    private var browserRestarts = 0
    private var candidates: Set<String> = []
    private var records: [String: IOSPairRecord] = [:]
    private var advertisements: [String: IOSBonjourAdvertisement] = [:]
    /// Identifiers per advertisement name that already triggered one record refresh for matching nothing.
    private var refreshed: [String: Set<String>] = [:]
    private var devices: [String: Device] = [:]
    private var nextToken: UInt64 = 0

    private nonisolated let access = Mutex<IOSLocalNetworkAccess>(.unknown)
    private nonisolated let losses = Mutex<[String: String]>([:])
    private nonisolated let deferred = Mutex<Set<String>>([])

    public init(
        transport: any IOSDirectNetworkTransport,
        pairRecords: any IOSPairRecordReading,
        knownUDIDs: @escaping @Sendable () async -> [String] = { [] },
        pairedUDIDs: @escaping @Sendable () async -> [String] = { [] },
        browser: any IOSBonjourBrowsing = IOSNWBonjourBrowser(),
        resolver: any IOSServiceResolving = IOSDNSServiceResolver(),
        heartbeatLease: any IOSNetworkHeartbeatLease = UnsharedIOSNetworkHeartbeatLease(),
        retryDelay: @escaping @Sendable (Int) -> Duration = IOSNetworkDiscovery.defaultRetryDelay,
        browserRestartDelay: @escaping @Sendable (Int) -> Duration = IOSNetworkDiscovery.defaultBrowserRestartDelay,
        pathWatcher: any IOSLocalNetworkPathWatching = IOSNWLocalNetworkPathWatch(),
        stableConnection: Duration = IOSNetworkDiscovery.defaultStableConnection,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.stableConnection = stableConnection
        self.clock = clock
        self.pathWatcher = pathWatcher
        self.transport = transport
        self.pairRecords = pairRecords
        self.knownUDIDs = knownUDIDs
        self.pairedUDIDs = pairedUDIDs
        self.browser = browser
        self.resolver = resolver
        self.heartbeatLease = heartbeatLease
        self.retryDelay = retryDelay
        self.browserRestartDelay = browserRestartDelay
    }

    /// The Local Network state the browser last reported.
    public nonisolated var localNetworkAccess: IOSLocalNetworkAccess {
        access.withLock { $0 }
    }

    /// Why the heartbeat of `udid` last ended (`timeout`, `sleepy`, `connection`, `refused`, `unreachable`, or `unresolved` /
    /// `endpoint` / `open` when it never started); nil while it never failed or after it came back.
    public nonisolated func lastLossReason(of udid: String) -> String? {
        losses.withLock { $0[udid] }
    }

    /// UDIDs currently advertised on Bonjour whose heartbeat is deferred because another Trail holds them.
    public nonisolated var deferredUDIDs: Set<String> {
        deferred.withLock { $0 }
    }

    /// Starts browsing. `onChange(udid, ip)` reports a phone present on the network with its IP, `nil` when gone.
    /// `onDeferredChange` fires whenever the set of Bonjour-seen phones held by another Trail changes.
    /// `onAccessChange` fires whenever `localNetworkAccess` changes.
    public func start(
        onChange: @escaping @Sendable (_ udid: String, _ address: String?) -> Void,
        onDeferredChange: (@Sendable () -> Void)? = nil,
        onAccessChange: (@Sendable () -> Void)? = nil
    ) {
        guard !running else { return }
        running = true
        self.onChange = onChange
        self.onDeferredChange = onDeferredChange
        self.onAccessChange = onAccessChange
        startBrowsing()
        let leaseChanges = heartbeatLease.changes()
        leaseWatch = Task { [weak self] in
            for await _ in leaseChanges {
                await self?.reevaluateDeferred()
            }
        }
        heartbeatLease.watchReleaseRequests { [weak self] udid in
            await self?.surrender(udid)
        }
        Task { [weak self] in await self?.addKnownCandidates() }
    }

    private func startBrowsing() {
        let events = browser.start()
        browsing = Task { [weak self] in
            for await event in events {
                await self?.handle(event)
            }
        }
    }

    /// 2, 4, 8 … 60 s between restarts of a browser that failed for good.
    public static func defaultBrowserRestartDelay(_ restarts: Int) -> Duration {
        .seconds(min(60, 1 << min(restarts, 6)))
    }

    /// A browser that failed for good is replaced after a bounded backoff; what was found stays.
    private func restartBrowsing(after message: String) {
        browserRestarts += 1
        let delay = browserRestartDelay(browserRestarts)
        Self.logger.notice(
            "network browser failed; restarting",
            ["error": .private(message), "restarts": .public(browserRestarts)]
        )
        browser.stop()
        browsing?.cancel()
        browsing = nil
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.resumeBrowsing()
        }
    }

    private func resumeBrowsing() {
        guard running, browsing == nil else { return }
        startBrowsing()
    }

    public func stop() {
        guard running else { return }
        running = false
        onChange = nil
        onDeferredChange = nil
        onAccessChange = nil
        stopPathWatch()
        pathDenied = false
        browserDenied = false
        browser.stop()
        browsing?.cancel()
        browsing = nil
        leaseWatch?.cancel()
        leaseWatch = nil
        for (udid, device) in devices {
            tearDown(device)
            transport.clearEndpoint(udid: udid)
        }
        devices = [:]
        advertisements = [:]
        refreshed = [:]
        candidates = []
        records = [:]
        deferred.withLock { $0 = [] }
        access.withLock { $0 = .unknown }
    }

    /// Phones that may be on the network: the ones usbmuxd lists (any transport) and the ones Trail remembers.
    public func addCandidates(_ udids: [String]) async {
        guard running else { return }
        let new = udids.filter { IOSDeviceUDID.isWellFormed($0) && !candidates.contains($0) }
        guard !new.isEmpty else { return }
        candidates.formUnion(new)
        var changed = false
        for udid in new where await refreshRecord(udid) { changed = true }
        if changed { await reevaluateAll() }
    }

    // MARK: Browser

    private func handle(_ event: IOSBonjourBrowserEvent) async {
        guard running else { return }
        switch event {
        case let .added(advertisement), let .changed(advertisement):
            advertisements[advertisement.name] = advertisement
            await evaluate(advertisement, mayRefresh: true)
        case let .removed(name):
            advertisements[name] = nil
            refreshed[name] = nil
            for (udid, device) in devices where (device.phase == .waiting || device.phase == .deferred) && device.advertisement == name {
                // A phone that comes and goes takes its advertisement with it: dropping it here would forget how
                // often it did. Its scheduled retry drops it when it is still gone by then.
                if device.retry != nil, device.shortConnections > 0 { continue }
                if !advertisements.values.contains(where: { match($0) == udid }) {
                    device.retry?.cancel()
                    devices[udid] = nil
                    setDeferred(udid, false)
                }
            }
        case let .state(state):
            switch state {
            case .ready:
                browserRestarts = 0
                // A browser that is ready does not prove the permission came back: the path watch is the
                // one that says so, and it still says denied.
                if !pathDenied { setAccess(.available) }
            case .localNetworkDenied:
                if setAccess(.denied) {
                    Self.logger.notice("Local Network access denied: iPhones on Wi-Fi cannot be found")
                }
                // A browser denied stays waiting after the grant: the watch says when to
                // start it again.
                browserDenied = true
                startPathWatch()
            case let .failed(message):
                Self.logger.debug("network browser waiting", ["error": .private(message)])
            case let .terminated(message):
                restartBrowsing(after: message)
            }
        }
    }

    private func addKnownCandidates() async {
        await addCandidates(await knownUDIDs())
    }

    // MARK: Pair records

    /// Reads (or re-reads) the record of `udid`; true when it changed.
    private func refreshRecord(_ udid: String) async -> Bool {
        do {
            let record = try await pairRecords.readPairRecord(udid: udid)
            guard running else { return false }
            guard let record else {
                Self.logger.debug("no pair record for the candidate", ["device": .id(udid)])
                return records.removeValue(forKey: udid) != nil
            }
            let changed = records[udid]?.hostID != record.hostID || records[udid]?.data != record.data
            records[udid] = record
            return changed
        } catch {
            Self.logger.debug(
                "pair record read failed",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return false
        }
    }

    private func refreshAllRecords() async -> Bool {
        let udids = await knownUDIDs() + pairedUDIDs()
        candidates.formUnion(udids.filter { IOSDeviceUDID.isWellFormed($0) })
        var changed = false
        for udid in candidates.sorted() where await refreshRecord(udid) { changed = true }
        return changed
    }

    private func reevaluateAll() async {
        for advertisement in advertisements.values.sorted(by: { $0.name < $1.name }) {
            guard running else { return }
            await evaluate(advertisement, mayRefresh: false)
        }
    }

    private func match(_ advertisement: IOSBonjourAdvertisement) -> String? {
        records.keys.sorted().first {
            IOSPairingAuthTag.matches(
                hostID: records[$0]?.hostID ?? "",
                identifier: advertisement.identifier,
                authTags: advertisement.authTags
            )
        }
    }

    // MARK: Matching and connecting

    private func evaluate(_ advertisement: IOSBonjourAdvertisement, mayRefresh: Bool) async {
        var udid = match(advertisement)
        // Matches nothing: a re-pair changed the HostID, or the phone is new. Read the records again once per
        // advertisement identifier (it rotates), then try again.
        if udid == nil, mayRefresh, refreshed[advertisement.name, default: []].insert(advertisement.identifier).inserted {
            _ = await refreshAllRecords()
            guard running, advertisements[advertisement.name] == advertisement else { return }
            udid = match(advertisement)
        }
        guard let udid else {
            Self.logger.debug("advertisement matches no candidate", ["service": .private(advertisement.name)])
            return
        }
        if let device = devices[udid] {
            guard device.phase == .waiting || device.phase == .deferred else { return }
            // A phone that comes and goes advertises itself every time: its retry is already
            // scheduled and picks up the new advertisement.
            if device.retry != nil, device.shortConnections >= Self.shortConnectionsBeforeWaiting {
                devices[udid]?.advertisement = advertisement.name
                return
            }
            device.retry?.cancel()
        }
        await connect(
            udid,
            advertisement: advertisement.name,
            failures: devices[udid]?.failures ?? 0,
            shortConnections: devices[udid]?.shortConnections ?? 0
        )
    }

    private func connect(
        _ udid: String,
        advertisement name: String,
        failures: Int,
        shortConnections: Int = 0
    ) async {
        nextToken += 1
        let token = nextToken
        guard let lease = heartbeatLease.acquire(udid: udid) else {
            let wasDeferred = devices[udid]?.phase == .deferred
            devices[udid] = Device(token: token, phase: .deferred, advertisement: name, failures: 0)
            setDeferred(udid, true)
            if !wasDeferred {
                Self.logger.debug("heartbeat deferred: another Trail holds the device", ["device": .id(udid)])
            }
            return
        }
        setDeferred(udid, false)
        devices[udid] = Device(
            token: token,
            phase: .connecting,
            advertisement: name,
            failures: failures,
            shortConnections: shortConnections,
            lease: lease
        )
        guard let record = records[udid], let advertisement = advertisements[name] else {
            return fail(udid, token: token, reason: .unresolved, detail: "pair record or advertisement gone")
        }
        let address = await resolver.resolveIPv4(of: advertisement)
        guard running, devices[udid]?.token == token else { return }
        guard let address else {
            return fail(udid, token: token, reason: .unresolved, detail: "service did not resolve to an IPv4 address")
        }
        do {
            try transport.setEndpoint(udid: udid, ip: address, pairRecord: record.data)
        } catch {
            return fail(udid, token: token, reason: .endpoint, detail: "\(error)")
        }
        let (stream, continuation) = AsyncStream<IOSPresenceEvent>.makeStream(bufferingPolicy: .unbounded)
        let handle: any IOSPresenceHandle
        do {
            handle = try transport.openPresence(udid: udid) { continuation.yield($0) }
        } catch {
            continuation.finish()
            return fail(udid, token: token, reason: .open, detail: "\(error)")
        }
        let consumer = Task { [weak self] in
            for await event in stream {
                await self?.presence(event, udid: udid, token: token, address: address)
            }
        }
        devices[udid]?.handle = handle
        devices[udid]?.events = continuation
        devices[udid]?.consumer = consumer
        Self.logger.debug("heartbeat opened", ["device": .id(udid), "address": .private(address)])
    }

    private func presence(_ event: IOSPresenceEvent, udid: String, token: UInt64, address: String) {
        guard running, var device = devices[udid], device.token == token else { return }
        switch event {
        case let .alive(interval):
            device.phase = .alive
            if device.aliveSince == nil { device.aliveSince = clock.now() }
            devices[udid] = device
            losses.withLock { $0[udid] = nil }
            Self.logger.info("iPhone on the network", ["device": .id(udid), "interval": .public(interval)])
            onChange?(udid, address)
        case let .lost(reason, message):
            let wasAlive = device.phase == .alive
            let lived = device.aliveSince.map { Duration.nanoseconds(clock.now() &- $0) }
            Self.logger.info("iPhone left the network", [
                "device": .id(udid),
                "reason": .public(IOSNetworkLossReason(library: reason)),
                "lived": .public(lived),
                "message": .private(message),
            ])
            if let lived {
                if lived >= stableConnection {
                    device.failures = 0
                    device.shortConnections = 0
                } else {
                    device.shortConnections += 1
                }
            }
            device.aliveSince = nil
            tearDown(device)
            transport.clearEndpoint(udid: udid)
            losses.withLock { $0[udid] = reason }
            device.lease = nil
            device.handle = nil
            device.events = nil
            device.consumer = nil
            device.phase = .waiting
            devices[udid] = device
            if wasAlive { onChange?(udid, nil) }
            // Measured: Local Network turned off ends a live heartbeat as `timeout`, and a new socket
            // as `unreachable`. A phone going to sleep says so; anything else may be the permission: look once.
            if IOSNetworkLossReason(library: reason) != .sleepy { startPathWatch() }
            scheduleRetry(udid)
        }
    }

    private func fail(_ udid: String, token: UInt64, reason: IOSNetworkLossReason, detail: String) {
        guard var device = devices[udid], device.token == token else { return }
        Self.logger.debug(
            "direct connection not started",
            ["device": .id(udid), "reason": .public(reason), "detail": .private(detail)]
        )
        tearDown(device)
        transport.clearEndpoint(udid: udid)
        losses.withLock { $0[udid] = reason.rawValue }
        device.lease = nil
        device.handle = nil
        device.events = nil
        device.consumer = nil
        device.phase = .waiting
        devices[udid] = device
        // A denied Local Network fails the Bonjour resolve too (`unresolved`).
        startPathWatch()
        scheduleRetry(udid)
    }

    // MARK: Local Network path

    /// Sets the access state; true when it changed (and the owner was told).
    @discardableResult
    private func setAccess(_ new: IOSLocalNetworkAccess) -> Bool {
        let changed = access.withLock { current -> Bool in
            guard current != new else { return false }
            current = new
            return true
        }
        if changed { onAccessChange?() }
        return changed
    }

    /// Opens the one path watch unless one runs. The denial is the process's, so it answers for every phone.
    private func startPathWatch() {
        guard running, pathWatch == nil else { return }
        Self.logger.debug("watching the Local Network path")
        let verdicts = pathWatcher.watch()
        pathWatch = Task { [weak self] in
            for await verdict in verdicts {
                await self?.pathVerdict(verdict)
            }
        }
    }

    private func stopPathWatch() {
        pathWatch?.cancel()
        pathWatch = nil
    }

    private func pathVerdict(_ verdict: IOSLocalNetworkPathVerdict) async {
        guard running, pathWatch != nil else { return }
        switch verdict {
        case .denied:
            pathDenied = true
            if setAccess(.denied) {
                Self.logger.notice("Local Network access denied: iPhones on Wi-Fi cannot be reached")
            }
            // No retry loop against a permission that has to be granted: the grant itself wakes them.
            for (udid, device) in devices where device.phase == .waiting {
                device.retry?.cancel()
                devices[udid]?.retry = nil
            }
        case .allowed:
            // Only a grant after the watch itself saw the denial counts: a first `allowed` while the browser is
            // still denied would restart a browser that is denied again (a loop); keep watching instead.
            if !pathDenied, browserDenied {
                Self.logger.debug("Local Network path usable while the browser is denied; still watching")
                return
            }
            let wasDenied = pathDenied
            let restartsBrowser = browserDenied
            pathDenied = false
            browserDenied = false
            stopPathWatch()
            // Allowed without a denial seen: the failure was something else; the normal backoff goes on.
            guard wasDenied else { return }
            Self.logger.notice("Local Network access allowed again; reconnecting the waiting iPhones")
            setAccess(.available)
            // `stopPathWatch` cancelled the task this runs in: the reconnect gets a task of its own, so nothing
            // it awaits sees that cancellation.
            Task { [weak self] in await self?.resumeAfterGrant(restartsBrowser: restartsBrowser) }
        }
    }

    private func resumeAfterGrant(restartsBrowser: Bool) async {
        guard running else { return }
        await reconnectWaiting()
        if restartsBrowser, running {
            browser.stop()
            browsing?.cancel()
            browsing = nil
            startBrowsing()
        }
    }

    /// Reconnects at once every waiting phone that is still advertised (failures reset: the cause is gone).
    private func reconnectWaiting() async {
        let waiting = devices.compactMap { udid, device -> (String, String)? in
            guard device.phase == .waiting else { return nil }
            return (udid, device.advertisement)
        }.sorted { $0.0 < $1.0 }
        for (udid, preferredName) in waiting {
            guard running, devices[udid]?.phase == .waiting else { continue }
            devices[udid]?.retry?.cancel()
            let name = advertisements[preferredName] != nil
                ? preferredName
                : advertisements.values.sorted { $0.name < $1.name }.first { match($0) == udid }?.name
            guard let name else {
                devices[udid] = nil
                continue
            }
            await connect(udid, advertisement: name, failures: 0)
        }
    }

    /// Re-tries every Bonjour-advertised device that was deferred when another Trail held it.
    private func reevaluateDeferred() async {
        guard running else { return }
        let pending = devices.compactMap { udid, device -> (String, String)? in
            guard device.phase == .deferred else { return nil }
            return (udid, device.advertisement)
        }.sorted { $0.0 < $1.0 }
        for (udid, preferredName) in pending {
            guard running, devices[udid]?.phase == .deferred else { continue }
            let name = advertisements[preferredName] != nil
                ? preferredName
                : advertisements.values.sorted { $0.name < $1.name }.first { match($0) == udid }?.name
            guard let name else {
                devices[udid] = nil
                setDeferred(udid, false)
                continue
            }
            await connect(udid, advertisement: name, failures: 0)
        }
    }

    /// Gives up the heartbeat of `udid` when another Trail asks for the device (Take Over).
    private func surrender(_ udid: String) {
        guard running, let device = devices[udid] else { return }
        guard device.phase == .connecting || device.phase == .alive else { return }
        let wasAlive = device.phase == .alive
        Self.logger.info("surrendering Wi-Fi heartbeat to another Trail", ["device": .id(udid)])
        tearDown(device)
        transport.clearEndpoint(udid: udid)
        let activeName = advertisements[device.advertisement] != nil
            ? device.advertisement
            : advertisements.values.sorted { $0.name < $1.name }.first { match($0) == udid }?.name
        if let activeName {
            nextToken += 1
            devices[udid] = Device(token: nextToken, phase: .deferred, advertisement: activeName, failures: 0)
            setDeferred(udid, true)
        } else {
            devices[udid] = nil
            setDeferred(udid, false)
        }
        if wasAlive { onChange?(udid, nil) }
    }

    private func setDeferred(_ udid: String, _ isDeferred: Bool) {
        let changed = deferred.withLock { set -> Bool in
            if isDeferred {
                return set.insert(udid).inserted
            }
            return set.remove(udid) != nil
        }
        if changed { onDeferredChange?() }
    }

    private func scheduleRetry(_ udid: String) {
        // Denied: retrying cannot help; `reconnectWaiting` runs when the permission is granted.
        guard !pathDenied, var device = devices[udid] else { return }
        device.failures += 1
        let token = device.token
        let delay = retryDelay(device.failures)
        device.retry = Task { [weak self, clock] in
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            await self?.retry(udid, token: token)
        }
        devices[udid] = device
    }

    private func retry(_ udid: String, token: UInt64) async {
        guard running, let device = devices[udid], device.token == token, device.phase == .waiting else { return }
        // Still advertised? Prefer the service the phone was last seen on; it may have come back under another name.
        let name = advertisements[device.advertisement] != nil
            ? device.advertisement
            : advertisements.values.sorted { $0.name < $1.name }.first { match($0) == udid }?.name
        guard let name else {
            devices[udid] = nil
            return
        }
        await connect(
            udid,
            advertisement: name,
            failures: device.failures,
            shortConnections: device.shortConnections
        )
    }

    /// Ends the heartbeat of `device` and releases its lease once the socket closed. The close blocks
    /// until the library's thread ended: never on the actor.
    private nonisolated func tearDown(_ device: Device) {
        device.retry?.cancel()
        device.events?.finish()
        device.consumer?.cancel()
        let lease = device.lease
        if let handle = device.handle {
            DispatchQueue.global(qos: .utility).async {
                handle.close()
                lease?.release()
            }
        } else {
            lease?.release()
        }
    }
}
