import Foundation
#if canImport(Network) && canImport(Security)
import Network
#endif
import TrailLogging

/// A device as the client addresses it: the host it lives on plus its id on that host. Two Macs can
/// each have a device with the same native id (an AVD name, say), so the id alone is never enough.
public struct HostedDeviceID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let hostID: String
    public let deviceID: String

    public init(hostID: String, deviceID: String) {
        self.hostID = hostID
        self.deviceID = deviceID
    }

    /// `<host>/<device>`, each part percent-encoded so a `/` in either cannot shift the split. Stable:
    /// safe to save, and to use in a link.
    public var stringValue: String { "\(Self.encode(hostID))/\(Self.encode(deviceID))" }
    public var description: String { stringValue }

    public init?(stringValue: String) {
        let parts = stringValue.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let host = parts[0].removingPercentEncoding, !host.isEmpty,
              let device = parts[1].removingPercentEncoding, !device.isEmpty
        else { return nil }
        self.init(hostID: host, deviceID: device)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = Self(stringValue: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a hosted device id."))
        }
        self = id
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(stringValue)
    }

    private static let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    private static func encode(_ part: String) -> String {
        part.addingPercentEncoding(withAllowedCharacters: allowed) ?? part
    }
}

/// One device of the united catalog, with the host it came from.
public struct HostedDevice: Hashable, Sendable, Identifiable {
    public let id: HostedDeviceID
    public let descriptor: DeviceDescriptor
    /// The state of the device's host. A device of a host that is not `connected` stays in the
    /// catalog with its last known descriptor, so a surface shows it greyed out instead of letting it
    /// vanish; `isAvailable` says whether it can be used now.
    public let hostState: HostConnectionState

    public var isAvailable: Bool { hostState.isConnected }
}

/// A host of the catalog with where its connection stands.
public struct HostedCatalogEntry: Sendable, Identifiable {
    public let host: TrailHost
    public let state: HostConnectionState
    /// The client of the host's connection, for the operations of its devices (mirror, input,
    /// start, take over). nil only while the catalog is stopped. Not part of equality: a client is
    /// replaced only together with a change of `host` or `state`.
    public let client: TrailClient?
    public var id: String { host.id }
}

extension HostedCatalogEntry: Hashable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host == rhs.host && lhs.state == rhs.state
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(host)
        hasher.combine(state)
    }
}

/// Everything a surface draws from the catalog, in one value so the pieces never disagree.
public struct HostedCatalogSnapshot: Hashable, Sendable {
    /// Local host first, then the others in directory order.
    public let hosts: [HostedCatalogEntry]
    /// Host by host in that order; within a host, as its daemon lists them.
    public let devices: [HostedDevice]
}

/// What the catalog needs from one host: its connection state and its device list. Closures so tests
/// use fakes without a daemon.
struct HostSource: Sendable {
    var start: @Sendable () async -> Void
    var stop: @Sendable () async -> Void
    var states: @Sendable () async -> AsyncStream<HostConnectionState>
    var devices: @Sendable () -> AsyncThrowingStream<DeviceList, any Error>
    /// Starts the connection over now, also out of a terminal state (`HostConnection.reconnect`).
    var reconnect: @Sendable () async -> Void = {}
    /// The client behind the source, handed to surfaces through `HostedCatalogEntry.client`.
    var client: TrailClient?

    static func live(_ connection: HostConnection) -> HostSource {
        HostSource(
            start: { await connection.start() },
            stop: { await connection.stop() },
            states: { await connection.states() },
            devices: {
                let observed = connection.client.observe(TrailObservationTopic<DeviceList>.devices)
                return AsyncThrowingStream { continuation in
                    let task = Task {
                        do {
                            for try await item in observed {
                                if case let .value(list, _) = item { continuation.yield(list) }
                            }
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            },
            reconnect: { await connection.reconnect() },
            client: connection.client
        )
    }
}

/// The union of the devices of every host in a `HostDirectory`, event-driven: it follows the
/// directory's changes, each host's connection state, and each connected host's `devices`
/// observation. No timer anywhere.
///
/// A host that drops keeps its devices in the list, marked unavailable (`HostedDevice.hostState`).
/// A host removed from the directory takes its devices with it.
public actor HostedCatalog {
    private static let logger = TrailLogger(.client, "hosted-catalog")

    private let directory: HostDirectory
    private let makeSource: @Sendable (TrailHost) -> HostSource
    private var order: [String] = []
    private var hostsByID: [String: TrailHost] = [:]
    private var states: [String: HostConnectionState] = [:]
    private var lists: [String: [DeviceDescriptor]] = [:]
    private var sources: [String: HostSource] = [:]
    private var stateTasks: [String: Task<Void, Never>] = [:]
    private var deviceTasks: [String: Task<Void, Never>] = [:]
    /// Tells which observation a finishing task belongs to; a newer one may have replaced it.
    private var deviceTokens: [String: UUID] = [:]
    private var directoryTask: Task<Void, Never>?
    private var observers: [UUID: AsyncStream<HostedCatalogSnapshot>.Continuation] = [:]
    private var last: HostedCatalogSnapshot?

    public init(directory: HostDirectory, clientKind: TrailClientKind = .desktop) {
        self.init(directory: directory) { host in
            HostSource.live(HostConnection(host: host, clientKind: clientKind))
        }
    }

    init(directory: HostDirectory, makeSource: @escaping @Sendable (TrailHost) -> HostSource) {
        self.directory = directory
        self.makeSource = makeSource
    }

    public var snapshot: HostedCatalogSnapshot { build() }

    /// The catalog now, then again after every change. Latest wins if the consumer is slow.
    public func changes() -> AsyncStream<HostedCatalogSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: HostedCatalogSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(build())
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    /// Begins following the directory; connections open as hosts appear. Idempotent. When it
    /// returns, the hosts the directory had are already in the snapshot (connecting), so a surface
    /// never sees an empty catalog before the first change arrives.
    public func start() async {
        guard directoryTask == nil else { return }
        let directory = directory
        do {
            await apply(try await directory.hosts())
        } catch {
            Self.logger.debug("The first host list could not be read.", ["errorType": .type(of: error)])
        }
        guard directoryTask == nil else { return }
        directoryTask = Task { [weak self] in
            for await hosts in await directory.changes() {
                await self?.apply(hosts)
            }
        }
    }

    /// Stops following and closes every connection. The last snapshot stays readable.
    public func stop() async {
        directoryTask?.cancel()
        directoryTask = nil
        for id in Array(sources.keys) { await drop(id, forget: false) }
    }

    /// Tries a host's connection again now instead of waiting for the next backoff step; the way
    /// out of `incompatible` after the person updated Trail.
    public func reconnect(id: String) async {
        await sources[id]?.reconnect()
    }

    /// Retries saved routes when the system reports a usable network path again.
    public func reconnectUnreachableHosts() async {
        for id in order {
            guard hostsByID[id]?.isLocal == false, case .unreachable = states[id] else { continue }
            await reconnect(id: id)
        }
    }

    #if canImport(Network) && canImport(Security)
    /// Tries a Bonjour route for a disconnected Mac. A new verified route is published by the
    /// directory and replaces the connection as soon as `apply` sees it.
    public func rediscover(id: String, fingerprintPrefix: String?, service: NWEndpoint) async {
        guard canRediscover(id: id),
              hostsByID[id]?.matchesBonjour(id: id, fingerprintPrefix: fingerprintPrefix) == true
        else { return }
        do {
            let resolved = try await MacResolver.resolve(service)
            try Task.checkCancellation()
            guard canRediscover(id: id) else { return }
            let sameRoute = try await directory.confirmRediscoveredAddress(
                resolved.host, port: resolved.port, id: id, fingerprintPrefix: fingerprintPrefix
            )
            guard sameRoute, canRediscover(id: id), !Task.isCancelled else { return }
            await reconnect(id: id)
        } catch is CancellationError {
            return
        } catch {
            Self.logger.debug("Bonjour route could not be verified.", ["host": .id(id), "errorType": .type(of: error)])
        }
    }

    private func canRediscover(id: String) -> Bool {
        guard sources[id] != nil, let state = states[id] else { return false }
        return !state.isConnected && !state.isTerminal
    }
    #endif

    // MARK: - Hosts

    private func apply(_ hosts: [TrailHost]) async {
        let ids = hosts.map(\.id)
        for id in Array(sources.keys) where !ids.contains(id) { await drop(id, forget: true) }
        order = ids
        for host in hosts {
            // A re-pairing of a Mac this device could not reach any more brings a new identity: the
            // old connection can never recover, so it is replaced. A renewal's new certificate (the
            // same address, a connection still working) waits for the next launch, as the client's
            // own connections do, so a weekly renewal never greys the devices out.
            if let old = hostsByID[host.id], sources[host.id] != nil,
               !old.reachesSameDaemon(as: host) || states[host.id] == .revoked
            {
                await drop(host.id, forget: false)
            }
            hostsByID[host.id] = host
            if sources[host.id] == nil { await adopt(host) }
        }
        publish()
    }

    private func adopt(_ host: TrailHost) async {
        let source = makeSource(host)
        sources[host.id] = source
        states[host.id] = .connecting
        let id = host.id
        // Subscribe before starting, so no state is missed.
        let stream = await source.states()
        stateTasks[id] = Task { [weak self] in
            for await state in stream { await self?.hostState(state, id: id) }
        }
        await source.start()
    }

    private func drop(_ id: String, forget: Bool) async {
        stateTasks[id]?.cancel()
        stateTasks[id] = nil
        deviceTasks[id]?.cancel()
        deviceTasks[id] = nil
        deviceTokens[id] = nil
        let source = sources[id]
        sources[id] = nil
        await source?.stop()
        if forget {
            hostsByID[id] = nil
            states[id] = nil
            lists[id] = nil
        }
    }

    private func hostState(_ state: HostConnectionState, id: String) {
        guard !Task.isCancelled, let source = sources[id] else { return }
        states[id] = state
        if state.isConnected {
            if deviceTasks[id] == nil { followDevices(id: id, source: source) }
        } else {
            // Not usable now: stop listening, keep the last list so the devices show greyed out.
            deviceTasks[id]?.cancel()
            deviceTasks[id] = nil
            deviceTokens[id] = nil
        }
        publish()
    }

    private func followDevices(id: String, source: HostSource) {
        let token = UUID()
        deviceTokens[id] = token
        deviceTasks[id] = Task { [weak self] in
            // The client's observation reconnects by itself and normally ends only when cancelled.
            // If it ends anyway while the host is up, subscribe again after a pause, so the list
            // never freezes waiting for a state change that may not come.
            var attempt = 0
            while !Task.isCancelled {
                do {
                    for try await list in source.devices() {
                        attempt = 0
                        await self?.devices(list.devices, id: id, token: token)
                    }
                    Self.logger.debug("A host's device observation ended; subscribing again.", ["host": .id(id)])
                } catch {
                    if Task.isCancelled { break }
                    Self.logger.debug(
                        "A host's device observation failed; subscribing again.",
                        ["host": .id(id), "errorType": .type(of: error)]
                    )
                }
                do {
                    try await Task.sleep(for: TrailLiveConnection.backoff(attempt: attempt))
                } catch {
                    break // Cancelled while waiting: the host went down or was forgotten.
                }
                attempt += 1
            }
            await self?.deviceObservationEnded(id: id, token: token)
        }
    }

    private func devices(_ descriptors: [DeviceDescriptor], id: String, token: UUID) {
        guard deviceTokens[id] == token else { return }
        lists[id] = descriptors
        publish()
    }

    private func deviceObservationEnded(id: String, token: UUID) {
        guard deviceTokens[id] == token else { return }
        deviceTasks[id] = nil
        deviceTokens[id] = nil
    }

    // MARK: - Snapshot

    private func build() -> HostedCatalogSnapshot {
        var entries: [HostedCatalogEntry] = []
        var devices: [HostedDevice] = []
        for id in order {
            guard let host = hostsByID[id] else { continue }
            let state = states[id] ?? .connecting
            entries.append(HostedCatalogEntry(host: host, state: state, client: sources[id]?.client))
            for descriptor in lists[id] ?? [] {
                devices.append(HostedDevice(
                    id: HostedDeviceID(hostID: id, deviceID: descriptor.deviceID),
                    descriptor: descriptor,
                    hostState: state
                ))
            }
        }
        return HostedCatalogSnapshot(hosts: entries, devices: devices)
    }

    private func publish() {
        let snapshot = build()
        guard snapshot != last else { return }
        last = snapshot
        for continuation in observers.values { continuation.yield(snapshot) }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }
}
