import Foundation
import TrailRuntime

/// What a reader of a debugger session needs, whether it owns the socket (``CDPConnection``) or
/// shares one (``CDPSessionLease``). Readers close what they are given; closing a lease only
/// gives the shared session back.
public protocol CDPSession: Sendable {
    func start() async
    func callMarkingEvents(
        _ method: String,
        params: some Encodable & Sendable
    ) async throws -> (result: Data, eventsBefore: Int)
    func subscribe(bufferingNewest limit: Int) async -> AsyncStream<CDPEvent>
    func close() async
}

public extension CDPSession {
    @discardableResult
    func call(_ method: String, params: some Encodable & Sendable = CDPNoParams()) async throws -> Data {
        try await callMarkingEvents(method, params: params).result
    }

    func callMarkingEvents(_ method: String) async throws -> (result: Data, eventsBefore: Int) {
        try await callMarkingEvents(method, params: CDPNoParams())
    }

    func subscribe() async -> AsyncStream<CDPEvent> {
        await subscribe(bufferingNewest: 4_096)
    }
}

extension CDPConnection: CDPSession {}

/// One debugger session on an app, shared by every Tool that reads it.
///
/// A React Native that allows one debugger at a time drops the older session when a new one
/// opens, so Logs, Network and Components must not each open their own. The session enables the
/// Runtime domain once and keeps the console it replayed and what came after: each lease sees that
/// history as the replay of a session of its own, so a console backfill reads the same either way.
public actor SharedCDPSession {
    public static let consoleHistoryLimit = 1_000

    private let connection: CDPConnection
    private var history: [CDPEvent] = []
    private var subscribers: [UInt64: (continuation: AsyncStream<CDPEvent>.Continuation, offset: Int)] = [:]
    private var nextSubscriberID: UInt64 = 0
    private var pump: Task<Void, Never>?
    private var ended = false
    private var endWaiters: [CheckedContinuation<Void, Never>] = []
    /// The connection's sequence of the last event the pump delivered here.
    private var deliveredSequence = 0
    private var deliveryWaiters: [(sequence: Int, continuation: CheckedContinuation<Void, Never>)] = []

    public init(connection: CDPConnection) {
        self.connection = connection
    }

    /// Attaches and enables the Runtime domain; its replay becomes the console history.
    public func open() async throws {
        // Subscribe before the socket reads anything: every event the connection counts must reach
        // the pump, or waiting for the replay below would wait for an event that never comes.
        let (events, baseline) = await connection.subscribeCountingEvents(bufferingNewest: 16_384)
        await connection.start()
        pump = Task { [weak self] in
            for await event in events { await self?.deliver(event) }
            await self?.finish()
        }
        let replayed: Int
        do {
            replayed = try await connection.callMarkingEvents("Runtime.enable").eventsBefore
        } catch {
            await connection.close()
            throw error
        }
        // The replay reaches the history through the pump, which can run after the answer: wait
        // for it, so the first lease already sees the whole replay.
        // Events counted before the subscription never reach the pump: only wait past the baseline.
        if replayed > baseline { await delivered(through: replayed) }
    }

    /// Returns once the pump delivered the connection's events up to `sequence`, or the session
    /// ended.
    private func delivered(through sequence: Int) async {
        guard !ended, deliveredSequence < sequence else { return }
        await withCheckedContinuation { deliveryWaiters.append((sequence, $0)) }
    }

    public var closeCause: CDPCloseCause? {
        get async { await connection.closeCause }
    }

    public var isEnded: Bool { ended }

    /// Returns when the socket has ended, for any reason.
    public func waitUntilEnded() async {
        guard !ended else { return }
        await withCheckedContinuation { endWaiters.append($0) }
    }

    public func close() async {
        await connection.close()
    }

    func lease(onRelease: @escaping @Sendable () async -> Void) -> CDPSessionLease {
        CDPSessionLease(shared: self, onRelease: onRelease)
    }

    func forward(_ method: String, params: some Encodable & Sendable) async throws -> Data {
        try await connection.call(method, params: params)
    }

    /// The console history, then every event from now on, numbered for this reader from 1.
    /// Answers how many of them were history (the reader's "replay").
    func subscribe(bufferingNewest limit: Int) -> (stream: AsyncStream<CDPEvent>, replayed: Int, id: UInt64) {
        let (stream, continuation) = AsyncStream<CDPEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(max(limit, history.count + 1))
        )
        for (index, event) in history.enumerated() {
            continuation.yield(CDPEvent(method: event.method, params: event.params, sequence: index + 1))
        }
        nextSubscriberID += 1
        let id = nextSubscriberID
        guard !ended else {
            continuation.finish()
            return (stream, history.count, id)
        }
        // Live events keep counting after the history this reader was given.
        subscribers[id] = (continuation, history.count - liveCount)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return (stream, history.count, id)
    }

    var historyCount: Int { history.count }

    func unsubscribe(_ id: UInt64) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }

    private var liveCount = 0

    private func deliver(_ event: CDPEvent) {
        liveCount += 1
        deliveredSequence = max(deliveredSequence, event.sequence)
        if Self.isConsole(event.method) {
            history.append(event)
            if history.count > Self.consoleHistoryLimit { history.removeFirst(history.count - Self.consoleHistoryLimit) }
        }
        for subscriber in subscribers.values {
            subscriber.continuation.yield(CDPEvent(
                method: event.method, params: event.params, sequence: liveCount + subscriber.offset
            ))
        }
        let ready = deliveryWaiters.filter { $0.sequence <= deliveredSequence }
        deliveryWaiters.removeAll { $0.sequence <= deliveredSequence }
        for waiter in ready { waiter.continuation.resume() }
    }

    private func finish() {
        ended = true
        for waiter in deliveryWaiters { waiter.continuation.resume() }
        deliveryWaiters.removeAll()
        for subscriber in subscribers.values { subscriber.continuation.finish() }
        subscribers.removeAll()
        for waiter in endWaiters { waiter.resume() }
        endWaiters.removeAll()
    }

    static func isConsole(_ method: String) -> Bool {
        method == "Runtime.consoleAPICalled" || method == "Runtime.exceptionThrown"
    }
}

/// One Tool's turn on a ``SharedCDPSession``. `Runtime.enable` is already on: the lease answers it
/// with the console history as the replay. Closing gives the session back; the socket stays.
public actor CDPSessionLease: CDPSession {
    private let shared: SharedCDPSession
    private let onRelease: @Sendable () async -> Void
    private var released = false
    private var replayed: Int?
    private var subscriptions: [UInt64] = []

    init(shared: SharedCDPSession, onRelease: @escaping @Sendable () async -> Void) {
        self.shared = shared
        self.onRelease = onRelease
    }

    public func start() async {}

    public func callMarkingEvents(
        _ method: String,
        params: some Encodable & Sendable
    ) async throws -> (result: Data, eventsBefore: Int) {
        if released { throw CDPError.closed("lease released") }
        if method == "Runtime.enable" {
            let history = await shared.historyCount
            return (Data("{}".utf8), replayed ?? history)
        }
        return (try await shared.forward(method, params: params), 0)
    }

    public func subscribe(bufferingNewest limit: Int) async -> AsyncStream<CDPEvent> {
        let (stream, replayed, id) = await shared.subscribe(bufferingNewest: limit)
        if self.replayed == nil { self.replayed = replayed }
        subscriptions.append(id)
        return stream
    }

    public func close() async {
        guard !released else { return }
        released = true
        for id in subscriptions { await shared.unsubscribe(id) }
        subscriptions.removeAll()
        await onRelease()
    }
}

/// The debugger sessions Trail holds, one per app on a device.
///
/// A Tool asks for a lease; the session opens with the first, is shared, and closes `idleGrace`
/// after the last lease goes. When another debugger takes the app, the app is **displaced**: no
/// lease is given until ``clearDisplacement(of:)``, so Trail never takes the app back on its own.
public actor ReactNativeInspectorSessions {
    public typealias Open = @Sendable (MetroTarget, MetroEndpoint) throws -> CDPConnection

    /// An app on one device, stable across relaunches (`logicalDeviceId` is per device and app).
    public struct Key: Hashable, Sendable {
        public let applicationID: String
        public let device: String

        public init(_ target: MetroTarget) {
            applicationID = target.appID ?? target.title
            device = target.logicalDeviceID ?? String(target.id.split(separator: "-").first ?? Substring(target.id))
        }
    }

    private struct Entry {
        let shared: SharedCDPSession
        let targetID: String
        var leases = 0
        var idleClose: Task<Void, Never>?
    }

    private let open: Open
    private let idleGrace: Duration
    private let clock: any RuntimeClock
    private var entries: [Key: Entry] = [:]
    private var opening: [Key: Task<SharedCDPSession, any Error>] = [:]
    private var displaced: [Key: String] = [:]
    private let displacementSignal = ChangeSignal<String>()

    /// Signals when an app is displaced by another debugger or taken back by Reconnect: the
    /// inspector status of every app on every device may have changed.
    public nonisolated func displacementChanges() -> AsyncStream<Void> {
        displacementSignal.changes()
    }

    public init(
        open: @escaping Open = { target, endpoint in try CDPConnection.open(target: target, origin: endpoint.origin) },
        idleGrace: Duration = .seconds(30),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.open = open
        self.idleGrace = idleGrace
        self.clock = clock
    }

    /// A turn on the app's session, opening it when nobody holds it.
    public func lease(target: MetroTarget, endpoint: MetroEndpoint) async throws -> CDPSessionLease {
        let key = Key(target)
        if let reason = displaced[key] { throw Self.displacedError(key, reason: reason) }
        let shared = try await session(for: key, target: target, endpoint: endpoint)
        guard var entry = entries[key], entry.shared === shared else {
            throw CDPError.closed("inspector session ended while opening")
        }
        entry.leases += 1
        entry.idleClose?.cancel()
        entry.idleClose = nil
        entries[key] = entry
        return await shared.lease { [weak self] in await self?.release(key, shared) }
    }

    /// Why the app is displaced, when another debugger took it.
    public func displacement(of target: MetroTarget) -> String? {
        displaced[Key(target)]
    }

    /// The user asked Trail to take the app again (Reconnect).
    public func clearDisplacement(of target: MetroTarget) {
        guard displaced.removeValue(forKey: Key(target)) != nil else { return }
        displacementSignal.notifyAll()
    }

    /// Sessions Trail holds now (diagnostics and tests).
    public var openSessionCount: Int { entries.count }

    private func session(for key: Key, target: MetroTarget, endpoint: MetroEndpoint) async throws -> SharedCDPSession {
        if let entry = entries[key] {
            // Same app instance: share it. A relaunch (new target) replaces the old session.
            if entry.targetID == target.id, !(await entry.shared.isEnded) { return entry.shared }
            entries.removeValue(forKey: key)
            entry.idleClose?.cancel()
            await entry.shared.close()
        }
        if let pending = opening[key] {
            let shared = try await pending.value
            register(key, shared, targetID: target.id)
            return shared
        }
        let open = open
        let task = Task<SharedCDPSession, any Error> {
            let shared = SharedCDPSession(connection: try open(target, endpoint))
            try await shared.open()
            return shared
        }
        opening[key] = task
        defer { opening.removeValue(forKey: key) }
        let shared = try await task.value
        register(key, shared, targetID: target.id)
        return shared
    }

    /// Records a just-opened session once, whichever of the callers waiting on it resumes first.
    private func register(_ key: Key, _ shared: SharedCDPSession, targetID: String) {
        guard entries[key]?.shared !== shared else { return }
        entries[key] = Entry(shared: shared, targetID: targetID)
        Task { [weak self] in
            await shared.waitUntilEnded()
            await self?.ended(key, shared)
        }
    }

    private func release(_ key: Key, _ shared: SharedCDPSession) {
        guard var entry = entries[key], entry.shared === shared else { return }
        entry.leases = max(0, entry.leases - 1)
        if entry.leases == 0 {
            let grace = idleGrace
            let clock = clock
            entry.idleClose = Task { [weak self] in
                do {
                    try await clock.sleep(for: grace)
                } catch is CancellationError {
                    // A new lease cancelled the close: the session stays.
                    return
                } catch {
                    ReactNativeLog.inspector.debug(
                        "Idle close of \(key.applicationID, privacy: .private) proceeding as if the grace elapsed: the grace sleep failed: \(String(describing: error), privacy: .private)"
                    )
                }
                await self?.closeIfIdle(key, shared)
            }
        }
        entries[key] = entry
    }

    private func closeIfIdle(_ key: Key, _ shared: SharedCDPSession) async {
        guard let entry = entries[key], entry.shared === shared, entry.leases == 0 else { return }
        entries.removeValue(forKey: key)
        await shared.close()
    }

    private func ended(_ key: Key, _ shared: SharedCDPSession) async {
        if let entry = entries[key], entry.shared === shared {
            entry.idleClose?.cancel()
            entries.removeValue(forKey: key)
        }
        if case let .displaced(reason) = await shared.closeCause {
            displaced[key] = reason
            displacementSignal.notifyAll()
            ReactNativeLog.inspector.debug(
                "Another debugger took \(key.applicationID, privacy: .hash); Trail waits for Reconnect"
            )
        }
    }

    static func displacedError(_ key: Key, reason: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "Another debugger took this app's JavaScript; reconnect to read it again.",
            details: [
                .init(key: "applicationId", value: key.applicationID),
                .init(key: "reason", value: "inspector_displaced"),
                .init(key: "detail", value: String(reason.prefix(200))),
            ]
        )
    }
}
