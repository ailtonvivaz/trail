import Foundation

extension RuntimeCoordinator {
    /// The screen of a Session this daemon already has, for a viewer that changes nothing on it:
    /// another Trail on this Mac showing a device this one holds.
    ///
    /// It waits for a live generation of `deviceID` and opens none. It rides that generation as a
    /// passive companion (`sessionGenerations`): no lease, so no presence, no agent control and no
    /// claim; idle retirement ignores it; it carries no touches; a failure through it never retires
    /// the generation. It ends when the generation starts retiring. Cancelling the caller while it
    /// waits ends the wait with `CancellationError`.
    public func watchScreenStream(deviceID: DeviceID) async throws -> ScreenStream {
        for await event in sessionGenerations(deviceID: deviceID) {
            guard case let .ready(access) = event else { continue }
            do {
                return try await WatchedScreenStream.open(on: access)
            } catch let error as TrailError where error.code == .sessionStale {
                // The generation began retiring between its publication and the subscription:
                // the next one is watched instead.
                RuntimeLog.session.debug("Watched generation retired before its screen stream opened", [
                    "device": .public(deviceID),
                    "generation": .public(access.generation),
                ])
            }
        }
        try Task.checkCancellation()
        throw TrailError(
            code: .daemonUnavailable,
            message: "Trail closed while waiting for a Session to watch.",
            retryable: true
        )
    }
}

/// One watched stream: the subscription opened inside a passive call on the generation's platform
/// connection, held open until the viewer closes it or the generation retires (which cancels the
/// passive call).
enum WatchedScreenStream {
    static func open(on access: PassiveSessionAccess) async throws -> ScreenStream {
        let ride = WatchedScreenStreamRide()
        let task = Task {
            do {
                try await access.withPlatformConnection(as: (any ScreenStreamOutputConnection).self) { output in
                    let subscription = try await output.openScreenStream()
                    guard await ride.hold(subscription) else { return }
                    await withTaskCancellationHandler {
                        await ride.waitForEnd()
                    } onCancel: {
                        Task { await ride.finish() }
                    }
                }
            } catch {
                await ride.fail(error)
            }
            await ride.finish()
        }
        let subscription: any PlatformScreenStreamSubscription
        do {
            subscription = try await withTaskCancellationHandler {
                try await ride.subscription()
            } onCancel: {
                Task { await ride.finish() }
            }
        } catch {
            await ride.finish()
            _ = await task.result
            throw error
        }
        return ScreenStream(
            streamID: "stream-watch-\(UUID().uuidString.lowercased())",
            deviceID: access.deviceID,
            sessionID: access.sessionID,
            generation: access.generation,
            codec: subscription.codec,
            next: { () async throws(ScreenStreamTerminal) -> ScreenStreamEvent? in
                do {
                    return try await subscription.next()
                } catch {
                    // Existential protocol dispatch erases typed throws; the contract holds here.
                    if let terminal = error as? ScreenStreamTerminal { throw terminal }
                    throw ScreenStreamTerminal.producerFailure(TrailError(
                        code: .hostTransportUnavailable,
                        message: "The watched screen stream producer terminated."
                    ))
                }
            },
            requestKeyframe: { subscription.requestKeyframe() },
            close: {
                await ride.finish()
                _ = await task.result
            }
        )
    }
}

/// Hands the subscription from the passive call to the viewer and ends both together.
private actor WatchedScreenStreamRide {
    private var held: (any PlatformScreenStreamSubscription)?
    private var failure: (any Error)?
    private var finished = false
    private var subscriptionWaiters: [CheckedContinuation<any PlatformScreenStreamSubscription, any Error>] = []
    private var endWaiters: [CheckedContinuation<Void, Never>] = []

    /// False when the ride already ended: the subscription is cancelled here.
    func hold(_ subscription: any PlatformScreenStreamSubscription) -> Bool {
        guard !finished else {
            subscription.cancel()
            return false
        }
        held = subscription
        let waiters = subscriptionWaiters
        subscriptionWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: subscription) }
        return true
    }

    func subscription() async throws -> any PlatformScreenStreamSubscription {
        if let held { return held }
        if finished { throw endedError() }
        return try await withCheckedThrowingContinuation { subscriptionWaiters.append($0) }
    }

    func fail(_ error: any Error) {
        if failure == nil { failure = error }
    }

    func waitForEnd() async {
        guard !finished else { return }
        await withCheckedContinuation { endWaiters.append($0) }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        held?.cancel()
        let error = endedError()
        let subscriptionWaiters = subscriptionWaiters
        self.subscriptionWaiters.removeAll()
        for waiter in subscriptionWaiters { waiter.resume(throwing: error) }
        let endWaiters = endWaiters
        self.endWaiters.removeAll()
        for waiter in endWaiters { waiter.resume() }
    }

    private func endedError() -> any Error {
        failure ?? TrailError(
            code: .sessionStale,
            message: "The watched Session ended before its screen stream opened.",
            retryable: true
        )
    }
}
