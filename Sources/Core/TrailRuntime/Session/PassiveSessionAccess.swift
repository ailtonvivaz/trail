import Foundation
import Synchronization

/// What a Session generation lets a passive companion read while it lives. It holds no
/// lease: it never opens, keeps or extends a Session, and idle retirement ignores it. It is valid
/// for one generation; every call after the generation starts retiring throws `session_stale`.
/// A failure through it never retires the generation (a real loss reaches the Runtime through the
/// device's own liveness, not through a companion's read).
///
/// Only the Runtime hands these out (`RuntimeCoordinator.sessionGenerations(deviceID:)`), opens
/// them with the generation and fences them before the teardown starts. It is not a cached
/// Session: it serves no user request and outlives nothing.
public struct PassiveSessionAccess: Sendable {
    private let slot: SessionSlot
    private let token: GenerationToken

    init(slot: SessionSlot, token: GenerationToken) {
        self.slot = slot
        self.token = token
    }

    public var deviceID: DeviceID { token.deviceID }
    public var sessionID: String { token.sessionID }
    public var generation: UInt64 { token.ordinal }

    /// Runs `body` on the platform connection of this generation. The call is aborted (its task
    /// cancelled) when the generation starts retiring, not waited for.
    public func withPlatformConnection<Connection: Sendable, Value: Sendable>(
        as type: Connection.Type,
        _ body: @escaping @Sendable (Connection) async throws -> Value
    ) async throws -> Value {
        try await slot.withPassiveConnection(as: type, token: token, body)
    }
}

/// A Session generation of a device appearing or going away, for passive companions.
public enum SessionGenerationEvent: Sendable {
    /// The generation passed its acquisition and is about to be handed to its first owner.
    case ready(PassiveSessionAccess)
    /// Retirement began: the access is already fenced, and the teardown (`sessionEnd`,
    /// connection shutdown) has not started.
    case ending(sessionID: String, generation: UInt64)
}

/// Fans the generations of every device's Session out to subscribers. Owned by the
/// `RuntimeCoordinator`, so it outlives a slot that a stop or restart replaces. Creates nothing:
/// it only relays what the slots publish.
final class SessionGenerationHub: Sendable {
    private struct State {
        var live: [DeviceID: PassiveSessionAccess] = [:]
        var subscribers: [DeviceID: [UInt64: AsyncStream<SessionGenerationEvent>.Continuation]] = [:]
        var nextSubscriberID: UInt64 = 0
        var finished = false
    }

    private let state = Mutex(State())

    /// The live generation of `deviceID`, if any, on subscribe; then each change. Never opens a
    /// Session.
    func stream(deviceID: DeviceID) -> AsyncStream<SessionGenerationEvent> {
        let (stream, continuation) = AsyncStream<SessionGenerationEvent>.makeStream(
            bufferingPolicy: .unbounded
        )
        let subscriberID: UInt64? = state.withLock { state in
            guard !state.finished else { return nil }
            state.nextSubscriberID &+= 1
            let id = state.nextSubscriberID
            state.subscribers[deviceID, default: [:]][id] = continuation
            if let live = state.live[deviceID] {
                continuation.yield(.ready(live))
            }
            return id
        }
        guard let subscriberID else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { state in
                state.subscribers[deviceID]?[subscriberID] = nil
                if state.subscribers[deviceID]?.isEmpty == true {
                    state.subscribers[deviceID] = nil
                }
            }
        }
        return stream
    }

    func publish(_ access: PassiveSessionAccess) {
        state.withLock { state in
            guard !state.finished else { return }
            state.live[access.deviceID] = access
            let targets = state.subscribers[access.deviceID].map { Array($0.values) } ?? []
            for continuation in targets {
                continuation.yield(.ready(access))
            }
        }
    }

    /// Idempotent, and a no-op for a generation that was never published (a creation that failed
    /// or was cancelled before it reached ready).
    func end(deviceID: DeviceID, sessionID: String, generation: UInt64) {
        state.withLock { state in
            guard let live = state.live[deviceID],
                  live.sessionID == sessionID,
                  live.generation == generation
            else { return }
            state.live[deviceID] = nil
            let targets = state.subscribers[deviceID].map { Array($0.values) } ?? []
            for continuation in targets {
                continuation.yield(.ending(sessionID: sessionID, generation: generation))
            }
        }
    }

    /// Subscribers of `deviceID` right now: the companions `session probe` lists.
    func companionCount(deviceID: DeviceID) -> Int {
        state.withLock { $0.subscribers[deviceID]?.count ?? 0 }
    }

    /// The Runtime is closing: every stream ends.
    func finish() {
        let continuations = state.withLock { state -> [AsyncStream<SessionGenerationEvent>.Continuation] in
            state.finished = true
            state.live = [:]
            let all = state.subscribers.values.flatMap(\.values)
            state.subscribers = [:]
            return all
        }
        for continuation in continuations { continuation.finish() }
    }
}
