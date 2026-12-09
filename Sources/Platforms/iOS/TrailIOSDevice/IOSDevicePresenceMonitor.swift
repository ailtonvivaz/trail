import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// Keeps the picture of reachable devices current and tells the catalog when it changed: USB from the usbmuxd
/// `Listen` stream, the network from the direct discovery (`IOSNetworkDiscovery`, heartbeat presence, no usbmuxd).
/// Nothing runs until the first `currentDevices()` or `changes()`; the listener survives usbmuxd restarts (it
/// reconnects and re-reads the snapshot) and everything stops with `stop()`.
public final class IOSDevicePresenceMonitor: Sendable {
    private static let logger = TrailLogger(.ios, "device-presence")

    /// How long a USB `.detached` during an expected CMIO configuration switch is held before
    /// publishing a genuine cable disconnect.
    public static let defaultUSBReenumerationGrace: Duration = .milliseconds(2500)

    private struct State {
        var registry = IOSDeviceRegistry()
        var isSynced = false
        var listener: Task<Void, Never>?
        var subscribers: [UInt64: AsyncStream<Void>.Continuation] = [:]
        var nextSubscriber: UInt64 = 0
        var discoveryStarted = false
        /// Waits for the user's Local Network gesture, then starts the discovery (nil once started or when it is not waiting).
        var intentWatch: Task<Void, Never>?
        /// The last discovery start/stop, so a stop and a restart run in order.
        var discoveryOperations: Task<Void, Never>?
        /// Per-UDID window during which a USB detach+reattach is expected (macOS CMIO USB Config 4↔5).
        var expectedUSBReenumerationUntil: [String: ContinuousClock.Instant] = [:]
        /// Active detach-absorption grace timers by UDID, cancelled as soon as USB re-attaches.
        var deferredUSBDetaches: [String: Task<Void, Never>] = [:]
    }

    private let client: USBMuxdClient
    private let reconnectDelay: Duration
    private let usbReenumerationGrace: Duration
    /// The direct network path; nil where the device library is absent (no Wi-Fi presence then).
    private let discovery: IOSNetworkDiscovery?
    /// The discovery browses Bonjour, which asks for Local Network: it starts only after the user's gesture.
    private let localNetwork: LocalNetworkIntent
    private let state = Mutex(State())

    public init(
        client: USBMuxdClient = USBMuxdClient(),
        reconnectDelay: Duration = .seconds(2),
        usbReenumerationGrace: Duration = IOSDevicePresenceMonitor.defaultUSBReenumerationGrace,
        discovery: IOSNetworkDiscovery? = nil,
        localNetwork: LocalNetworkIntent = LocalNetworkIntent()
    ) {
        self.localNetwork = localNetwork
        self.client = client
        self.reconnectDelay = reconnectDelay
        self.usbReenumerationGrace = usbReenumerationGrace
        self.discovery = discovery
    }

    /// Marks `udid` as expecting a brief macOS USB configuration switch (e.g. iOS 26 CMIO Config 4↔5)
    /// within `window`. A USB detach during that window is held briefly so the UI never flashes
    /// "Disconnected" when the cable re-enumerates cleanly.
    public func expectUSBReenumeration(udid: String, for window: Duration) {
        let deadline = ContinuousClock.now.advanced(by: window)
        state.withLock { state in
            if let existing = state.expectedUSBReenumerationUntil[udid], existing > deadline {
                return
            }
            state.expectedUSBReenumerationUntil[udid] = deadline
        }
    }

    /// True while `udid` is inside an expected USB re-enumeration window or absorbing a detach.
    public func isExpectingUSBReenumeration(of udid: String) -> Bool {
        let now = ContinuousClock.now
        return state.withLock { state in
            if state.deferredUSBDetaches[udid] != nil { return true }
            guard let deadline = state.expectedUSBReenumerationUntil[udid] else { return false }
            if now < deadline { return true }
            state.expectedUSBReenumerationUntil.removeValue(forKey: udid)
            return false
        }
    }

    /// Whether the Local Network permission lets Trail see iPhones on Wi-Fi (nil without the direct path).
    public var localNetworkAccess: IOSLocalNetworkAccess? {
        discovery?.localNetworkAccess
    }

    /// Why the Wi-Fi heartbeat of `udid` last ended (see `IOSNetworkDiscovery.lastLossReason`).
    public func networkLossReason(of udid: String) -> String? {
        discovery?.lastLossReason(of: udid)
    }

    /// UDIDs currently advertised on Bonjour whose Wi-Fi heartbeat was deferred because another Trail holds them.
    public func deferredNetworkUDIDs() -> Set<String> {
        discovery?.deferredUDIDs ?? []
    }

    /// The devices reachable now. The first call reads a snapshot (and throws if usbmuxd cannot be
    /// reached); afterwards the listener keeps the answer current without touching the socket.
    public func currentDevices() async throws -> [IOSPresentDevice] {
        if !state.withLock({ $0.isSynced }) {
            let snapshot = try await client.listDevices()
            state.withLock {
                if !$0.isSynced {
                    $0.registry.replaceAll(with: snapshot)
                    $0.isSynced = true
                }
            }
            offerCandidates(snapshot)
        }
        ensureListening()
        return state.withLock { $0.registry.devices() }
    }

    /// Asks usbmuxd for its device list right now, over the monitor's client (the Doctor's proof that
    /// usbmuxd answers; `currentDevices()` serves from memory). Returns how many devices it lists.
    public func probeUSBMuxd() async throws -> Int {
        try await client.listDevices().count
    }

    /// The devices the listener knows now, from memory only (never the socket); `nil` until the
    /// first snapshot was read (and after `stop()`). While usbmuxd is gone it knows no device.
    public func knownDevices() -> [IOSPresentDevice]? {
        state.withLock { $0.isSynced ? $0.registry.devices() : nil }
    }

    /// A signal (latest-only) whenever a device appears, disappears or gains or loses a transport.
    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> UInt64 in
            state.nextSubscriber += 1
            state.subscribers[state.nextSubscriber] = continuation
            return state.nextSubscriber
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        ensureListening()
        return stream
    }

    public func stop() {
        let (listener, subscribers, deferred) = state.withLock { state in
            state.intentWatch?.cancel()
            defer {
                state.intentWatch = nil
                state.listener = nil
                state.subscribers = [:]
                state.isSynced = false
                state.registry = IOSDeviceRegistry()
                state.expectedUSBReenumerationUntil = [:]
                state.deferredUSBDetaches = [:]
            }
            return (state.listener, Array(state.subscribers.values), Array(state.deferredUSBDetaches.values))
        }
        listener?.cancel()
        for task in deferred { task.cancel() }
        stopDiscovery()
        for subscriber in subscribers { subscriber.finish() }
    }

    private func ensureListening() {
        state.withLock { state in
            guard state.listener == nil else { return }
            state.listener = Task.detached(priority: .utility) { [weak self] in
                await self?.listenLoop()
            }
        }
        startDiscovery()
    }

    private func startDiscovery() {
        guard let discovery else { return }
        guard localNetwork.isGranted else {
            watchForLocalNetworkIntent()
            return
        }
        state.withLock { state in
            guard !state.discoveryStarted else { return }
            state.discoveryStarted = true
            let previous = state.discoveryOperations
            state.discoveryOperations = Task { [weak self] in
                await previous?.value
                await discovery.start(
                    onChange: { [weak self] udid, address in
                        self?.setNetworkPresence(udid: udid, address: address)
                    },
                    onDeferredChange: { [weak self] in
                        self?.notifyDeferredChanged()
                    },
                    onAccessChange: { [weak self] in
                        // The catalog re-derives its explanation (and the Doctor its local_network check).
                        self?.notifyDeferredChanged()
                    }
                )
            }
        }
    }

    /// No Bonjour browse (so no Local Network prompt) until the user asked for Wi-Fi: waits for the gesture, then
    /// starts the discovery and offers it the phones usbmuxd already lists.
    private func watchForLocalNetworkIntent() {
        state.withLock { state in
            guard state.intentWatch == nil else { return }
            state.intentWatch = Task { [weak self, localNetwork] in
                guard await localNetwork.waitUntilGranted() != nil, !Task.isCancelled, let self else { return }
                self.state.withLock { $0.intentWatch = nil }
                let known = self.state.withLock { $0.isSynced ? $0.registry.devices().map(\.udid) : [] }
                Self.logger.debug("Local Network intent granted; the Wi-Fi discovery starts")
                self.startDiscovery()
                self.offerCandidates(udids: known)
            }
        }
    }

    private func stopDiscovery() {
        guard let discovery else { return }
        state.withLock { state in
            guard state.discoveryStarted else { return }
            state.discoveryStarted = false
            let previous = state.discoveryOperations
            state.discoveryOperations = Task {
                await previous?.value
                await discovery.stop()
            }
        }
    }

    /// A phone found alive on the network (`address`) or lost (nil); the discovery's one way in (tests drive it directly).
    func setNetworkPresence(udid: String, address: String?) {
        publish { $0.setNetwork(udid: udid, address: address) }
    }

    /// Signals subscribers when a Bonjour-seen phone enters or leaves the deferred-to-another-Trail set.
    private func notifyDeferredChanged() {
        let subscribers = state.withLock { Array($0.subscribers.values) }
        for subscriber in subscribers { subscriber.yield() }
    }

    /// The phones usbmuxd lists, over any transport, may be on the network: the discovery looks for them.
    private func offerCandidates(_ devices: [USBMuxdDevice]) {
        offerCandidates(udids: Array(Set(devices.map(\.udid))))
    }

    private func offerCandidates(udids: [String]) {
        guard let discovery, !udids.isEmpty, localNetwork.isGranted else { return }
        startDiscovery()
        state.withLock { state in
            let previous = state.discoveryOperations
            state.discoveryOperations = Task {
                await previous?.value
                await discovery.addCandidates(udids)
            }
        }
    }

    private func listenLoop() async {
        while !Task.isCancelled {
            do {
                // Listen first, snapshot second: events that arrive meanwhile stay buffered in the
                // stream and are applied after the snapshot, so nothing between the two is lost
                // (a detach of an id the snapshot lacks is ignored; a replayed attach is idempotent).
                let events = client.listen()
                let snapshot = try await client.listDevices()
                applyUSBMuxdSnapshot(snapshot)
                state.withLock { $0.isSynced = true }
                offerCandidates(snapshot)
                for try await event in events {
                    applyUSBMuxdEvent(event)
                    if case let .attached(device) = event { offerCandidates([device]) }
                }
                Self.logger.debug("usbmuxd Listen stream ended; reconnecting")
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug(
                    "usbmuxd listener lost; reconnecting",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
            }
            // usbmuxd is gone: nothing is known to be attached until it is back.
            publish { $0.clear() }
            try? await Task.sleep(for: reconnectDelay)
        }
    }

    /// Replaces USB entries from a `ListDevices` snapshot while preserving re-enumeration grace for
    /// any device currently inside an expected CMIO USB mode switch.
    private func applyUSBMuxdSnapshot(_ snapshot: [USBMuxdDevice]) {
        let now = ContinuousClock.now
        let incomingUSB = Set(snapshot.filter { $0.transport == .usb }.map(\.udid))
        let (reattached, newlyGraced, subscribers) = state.withLock { state -> ([Task<Void, Never>], [String], [AsyncStream<Void>.Continuation]) in
            let before = state.registry.devices()
            let previousUSB = Set(before.filter { $0.transports.contains(.usb) }.map(\.udid))
            var cancelled: [Task<Void, Never>] = []
            for udid in incomingUSB {
                if let task = state.deferredUSBDetaches.removeValue(forKey: udid) {
                    cancelled.append(task)
                }
            }
            var graced: [String] = []
            for udid in previousUSB.subtracting(incomingUSB) {
                if let deadline = state.expectedUSBReenumerationUntil[udid], now < deadline {
                    state.registry.beginUSBReenumeration(udid: udid)
                    if state.deferredUSBDetaches[udid] == nil {
                        graced.append(udid)
                    }
                }
            }
            state.registry.replaceAll(with: snapshot)
            let changed = state.registry.devices() != before
            return (cancelled, graced, changed ? Array(state.subscribers.values) : [])
        }
        for task in reattached { task.cancel() }
        for subscriber in subscribers { subscriber.yield() }
        for udid in newlyGraced { scheduleUSBReenumerationExpiry(for: udid) }
    }

    /// Applies a usbmuxd event, absorbing a brief USB detach when the device is inside an expected
    /// CMIO USB reconfiguration window (Config 4↔5).
    private func applyUSBMuxdEvent(_ event: USBMuxdEvent) {
        switch event {
        case let .attached(device) where device.transport == .usb:
            let cancelled = state.withLock { $0.deferredUSBDetaches.removeValue(forKey: device.udid) }
            cancelled?.cancel()
            publish { $0.apply(event) }
        case let .detached(muxID):
            let now = ContinuousClock.now
            let (graceUDID, subscribers) = state.withLock { state -> (String?, [AsyncStream<Void>.Continuation]) in
                let udid = state.registry.usbUDID(forMuxID: muxID)
                let expecting: Bool = {
                    guard let udid, let deadline = state.expectedUSBReenumerationUntil[udid] else { return false }
                    if now < deadline { return true }
                    state.expectedUSBReenumerationUntil.removeValue(forKey: udid)
                    return false
                }()
                let before = state.registry.devices()
                if expecting, let udid {
                    state.registry.beginUSBReenumeration(udid: udid)
                }
                state.registry.apply(event)
                let changed = state.registry.devices() != before
                return (expecting ? udid : nil, changed ? Array(state.subscribers.values) : [])
            }
            for subscriber in subscribers { subscriber.yield() }
            if let udid = graceUDID {
                scheduleUSBReenumerationExpiry(for: udid)
            }
        default:
            publish { $0.apply(event) }
        }
    }

    private func scheduleUSBReenumerationExpiry(for udid: String) {
        let grace = usbReenumerationGrace
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: grace)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.expireUSBReenumeration(for: udid)
        }
        let previous = state.withLock { state -> Task<Void, Never>? in
            let prev = state.deferredUSBDetaches[udid]
            state.deferredUSBDetaches[udid] = task
            return prev
        }
        previous?.cancel()
    }

    private func expireUSBReenumeration(for udid: String) {
        state.withLock { state in
            _ = state.deferredUSBDetaches.removeValue(forKey: udid)
        }
        publish { $0.endUSBReenumeration(udid: udid) }
    }

    /// Mutates the registry and signals the subscribers when the merged view changed.
    private func publish(_ mutate: (inout IOSDeviceRegistry) -> Void) {
        let subscribers = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            let before = state.registry.devices()
            mutate(&state.registry)
            return state.registry.devices() == before ? [] : Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.yield() }
    }
}
