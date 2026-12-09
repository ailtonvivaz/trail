import Foundation
import TrailLogging

/// `openLocationTripObservation` on the observation channel: the `locationTrip` topic as
/// a `LocationTripFollow` (an opened snapshot, then every later status).
///
/// The channel reconnects by itself: after the snapshot, `stale`, `current` and gap elements carry
/// no status and are skipped (the next value is the truth). Before the snapshot, `stale` fails the
/// open, as the follow read did when the daemon could not be reached.
enum LocationTripObservationBridge {
    private static let logger = TrailLogger(.client, "location-trip-observation")

    static func open(
        deviceID: String,
        upstream: AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error>
    ) async throws -> LocationTripFollow {
        let (events, eventsContinuation) = AsyncThrowingStream<LocationTripStatus, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let snapshot = LocationTripFirstStatus()
        let relay = Task {
            do {
                for try await observed in upstream {
                    switch observed {
                    case let .value(status, _), let .event(status, _):
                        let isSnapshot = await snapshot.deliver(status)
                        if !isSnapshot { eventsContinuation.yield(status) }
                    case let .stale(error):
                        let failedOpen = await snapshot.fail(error)
                        if failedOpen { return }
                        Self.logger.debug(
                            "Location trip observation stale; the channel reconnects",
                            ["device.id": .id(deviceID), "error.code": .public(error.code)]
                        )
                    case .current, .dropped, .resynchronized:
                        continue
                    }
                }
                try Task.checkCancellation()
                let ended = TrailClientError(
                    code: .daemonUnavailable,
                    message: "The Location trip observation ended.",
                    retryable: true
                )
                let failedOpen = await snapshot.fail(ended)
                if !failedOpen { eventsContinuation.finish() }
            } catch is CancellationError {
                _ = await snapshot.fail(CancellationError())
                eventsContinuation.finish()
            } catch {
                Self.logger.debug(
                    "Location trip observation ended with an error",
                    ["device.id": .id(deviceID), "error.type": .type(of: error)]
                )
                let failedOpen = await snapshot.fail(error)
                if !failedOpen { eventsContinuation.finish(throwing: error) }
            }
        }
        eventsContinuation.onTermination = { _ in relay.cancel() }

        let opened: LocationTripStatus
        do {
            opened = try await withTaskCancellationHandler {
                try await snapshot.value()
            } onCancel: {
                relay.cancel()
            }
        } catch {
            relay.cancel()
            eventsContinuation.finish()
            throw error
        }
        return LocationTripFollow(
            opened: LocationTripObservationOpened(
                streamID: "observation:locationTrip:\(deviceID):\(UUID().uuidString)",
                deviceID: opened.deviceID,
                snapshot: opened
            ),
            events: events,
            close: {
                relay.cancel()
                eventsContinuation.finish()
            }
        )
    }
}

/// The first status of the observation, or why there is none: resolved once.
private actor LocationTripFirstStatus {
    private var result: Result<LocationTripStatus, any Error>?
    private var waiters: [CheckedContinuation<LocationTripStatus, any Error>] = []

    /// True when `status` is the first one (the snapshot); false once the snapshot is settled.
    func deliver(_ status: LocationTripStatus) -> Bool {
        settle(.success(status))
    }

    /// True when the open had no snapshot yet and fails with `error`.
    func fail(_ error: any Error) -> Bool {
        settle(.failure(error))
    }

    func value() async throws -> LocationTripStatus {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func settle(_ outcome: Result<LocationTripStatus, any Error>) -> Bool {
        guard result == nil else { return false }
        result = outcome
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(with: outcome) }
        return true
    }
}
