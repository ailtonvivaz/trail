import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// How a physical iPhone is held, for its screen geometry (I1-g).
///
/// The iPhone does not report a turn by hand: `devicecontrol` answers the orientation only when asked
/// (DeviceControl reads it at connect and after its own turns, too). So while somebody observes the screen
/// geometry, the watch reads it every `readInterval` and signals a change; with nobody observing, it reads
/// nothing. A last-resort poll, declared in the daemon's `ObservationPollExceptions` (`ios_device_orientation`).
/// A turn Trail made itself is recorded at once, without waiting for the next read.
///
/// The orientation kept is the last NON-FLAT one: lying face up, the device keeps the interface where it was.
final class IOSDeviceOrientationWatch: Sendable {
    static let readInterval: Duration = .milliseconds(500)

    private static let logger = TrailLogger(.ios, "device-orientation")

    private struct State {
        var known: DevicePhysicalOrientation?
        var subscribers: [UInt64: AsyncStream<Void>.Continuation] = [:]
        var nextSubscriber: UInt64 = 0
        var poll: Task<Void, Never>?
        var finished = false
    }

    private let state = Mutex(State())
    private let deviceID: String
    private let clock: any RuntimeClock
    private let interval: Duration
    private let read: @Sendable () async throws -> IOSDeviceOrientationState

    init(
        deviceID: String,
        clock: any RuntimeClock,
        interval: Duration = readInterval,
        read: @escaping @Sendable () async throws -> IOSDeviceOrientationState
    ) {
        self.deviceID = deviceID
        self.clock = clock
        self.interval = interval
        self.read = read
    }

    /// The orientation known now; the first call reads it once. Nil when it could not be read.
    func current() async -> DevicePhysicalOrientation? {
        if let known = state.withLock({ $0.known }) { return known }
        await readOnce()
        return state.withLock { $0.known }
    }

    /// A turn Trail made (the device's answer to it).
    func record(_ orientation: DevicePhysicalOrientation) {
        update(orientation)
    }

    /// A signal each time the orientation changes; reads run while at least one stream is open.
    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> UInt64? in
            guard !state.finished else { return nil }
            state.nextSubscriber += 1
            state.subscribers[state.nextSubscriber] = continuation
            if state.poll == nil {
                state.poll = Task { [weak self] in await self?.pollUntilCancelled() }
            }
            return state.nextSubscriber
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.unsubscribe(id)
        }
        return stream
    }

    func finish() {
        let (subscribers, poll) = state.withLock { state -> ([AsyncStream<Void>.Continuation], Task<Void, Never>?) in
            state.finished = true
            defer {
                state.subscribers = [:]
                state.poll = nil
            }
            return (Array(state.subscribers.values), state.poll)
        }
        poll?.cancel()
        for subscriber in subscribers { subscriber.finish() }
    }

    private func unsubscribe(_ id: UInt64) {
        let poll = state.withLock { state -> Task<Void, Never>? in
            state.subscribers.removeValue(forKey: id)
            guard state.subscribers.isEmpty else { return nil }
            defer { state.poll = nil }
            return state.poll
        }
        poll?.cancel()
    }

    private func pollUntilCancelled() async {
        Self.logger.debug(
            "physical device orientation poll started",
            ["device": .id(deviceID), "pollException": .public("ios_device_orientation")]
        )
        let (seconds, attoseconds) = interval.components
        let step = UInt64(max(0, seconds)) * 1_000_000_000 + UInt64(max(0, attoseconds) / 1_000_000_000)
        while !Task.isCancelled {
            await readOnce()
            let (deadline, overflow) = clock.now().addingReportingOverflow(step)
            do {
                try await clock.sleep(untilMonotonicNanoseconds: overflow ? .max : deadline)
            } catch {
                Self.logger.debug("physical device orientation poll stopped", ["error.type": .type(of: error)])
                return
            }
        }
    }

    private func readOnce() async {
        do {
            update(try await read().nonFlatOrientation)
        } catch {
            // The next read retries; a lost tunnel ends the Session on its own.
            Self.logger.debug(
                "physical device orientation read failed",
                ["device": .id(deviceID), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    private func update(_ orientation: DevicePhysicalOrientation) {
        guard orientation != .unknown, orientation != .faceUp, orientation != .faceDown else { return }
        let subscribers = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            guard state.known != orientation else { return [] }
            state.known = orientation
            // The first reading too: a geometry read before it carried no orientation.
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.yield() }
    }
}
