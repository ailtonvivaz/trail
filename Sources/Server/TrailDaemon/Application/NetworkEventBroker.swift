import Foundation
import TrailRuntime
import TrailTools

enum NetworkEventStreamCloseReason: String, Codable, Hashable, Sendable {
    case clientRequest
    case disconnected
    case cancelled
    case trafficStopped
    case daemonShutdown
    case invalidated
}

enum NetworkEventDelivery: Sendable, Hashable {
    case event(NetworkEvent)
    case dropped(Int)
    case closed(NetworkEventStreamCloseReason)
}

actor NetworkEventSubscriber {
    private struct Buffered: Sendable {
        let delivery: NetworkEventDelivery
        let byteCount: Int
    }

    private let maximumEvents: Int
    private let maximumBytes: Int
    private var buffered: [Buffered] = []
    private var bufferedBytes = 0
    private var droppedCount = 0
    private var terminal: NetworkEventStreamCloseReason?
    private var finished = false
    private var waiter: CheckedContinuation<NetworkEventDelivery?, Never>?

    /// `replay` is queued before any live event: the traffic's retained events, so a client that
    /// subscribes after requests went through still sees them (B6). The bounds grow by the replay,
    /// so the live headroom stays what was configured; past it the oldest drop as usual.
    init(
        maximumEvents: Int,
        maximumBytes: Int,
        replay: [(event: NetworkEvent, byteCount: Int)] = []
    ) {
        precondition(maximumEvents > 0)
        precondition(maximumBytes > 0)
        let replayBytes = replay.reduce(0) { $0 + $1.byteCount }
        self.maximumEvents = maximumEvents + replay.count
        self.maximumBytes = maximumBytes + replayBytes
        buffered = replay.map { Buffered(delivery: .event($0.event), byteCount: $0.byteCount) }
        bufferedBytes = replayBytes
    }

    func enqueue(_ event: NetworkEvent, byteCount: Int) {
        guard terminal == nil else { return }
        guard byteCount <= maximumBytes else {
            droppedCount += 1
            resumeWaiterIfPossible()
            return
        }
        if let waiter, buffered.isEmpty, droppedCount == 0 {
            self.waiter = nil
            waiter.resume(returning: .event(event))
            return
        }
        while buffered.count >= maximumEvents || bufferedBytes + byteCount > maximumBytes {
            guard !buffered.isEmpty else {
                droppedCount += 1
                resumeWaiterIfPossible()
                return
            }
            let removed = buffered.removeFirst()
            bufferedBytes -= removed.byteCount
            if case .event = removed.delivery { droppedCount += 1 }
        }
        buffered.append(Buffered(delivery: .event(event), byteCount: byteCount))
        bufferedBytes += byteCount
        resumeWaiterIfPossible()
    }

    func reportDropped(_ count: Int) {
        guard terminal == nil, count > 0 else { return }
        droppedCount = count > Int.max - droppedCount ? Int.max : droppedCount + count
        resumeWaiterIfPossible()
    }

    func close(reason: NetworkEventStreamCloseReason) {
        guard terminal == nil else { return }
        terminal = reason
        resumeWaiterIfPossible()
    }

    func next() async -> NetworkEventDelivery? {
        if droppedCount > 0 {
            let count = droppedCount
            droppedCount = 0
            return .dropped(count)
        }
        if !buffered.isEmpty {
            let first = buffered.removeFirst()
            bufferedBytes -= first.byteCount
            return first.delivery
        }
        if let terminal {
            self.terminal = nil
            finished = true
            return .closed(terminal)
        }
        if finished { return nil }
        return await withCheckedContinuation { continuation in
            precondition(waiter == nil, "Only one Network event consumer is allowed.")
            waiter = continuation
        }
    }

    private func resumeWaiterIfPossible() {
        guard let waiter else { return }
        if droppedCount > 0 {
            self.waiter = nil
            let count = droppedCount
            droppedCount = 0
            waiter.resume(returning: .dropped(count))
        } else if !buffered.isEmpty {
            self.waiter = nil
            let first = buffered.removeFirst()
            bufferedBytes -= first.byteCount
            waiter.resume(returning: first.delivery)
        } else if let terminal {
            self.waiter = nil
            self.terminal = nil
            finished = true
            waiter.resume(returning: .closed(terminal))
        }
    }
}

actor NetworkEventBroker {
    private struct TrafficKey: Hashable, Sendable {
        let deviceID: DeviceID
        let trafficID: String
    }

    struct Subscription: Sendable {
        let id: UUID
        let deviceID: DeviceID
        let trafficID: String
        let subscriber: NetworkEventSubscriber
    }

    private struct Traffic: Sendable {
        var subscribers: [UUID: NetworkEventSubscriber] = [:]
        var retainedEvents: [(event: NetworkEvent, byteCount: Int)] = []
        var retainedBytes = 0
        var droppedRetainedEvents = 0
        var active = true
    }

    private let maximumEventsPerSubscriber: Int
    private let maximumBytesPerSubscriber: Int
    private let maximumRetainedEvents: Int
    private let maximumRetainedBytes: Int
    private var trafficByKey: [TrafficKey: Traffic] = [:]

    init(
        maximumEventsPerSubscriber: Int = 256,
        maximumBytesPerSubscriber: Int = 4 * 1_024 * 1_024,
        maximumRetainedEvents: Int = 512,
        maximumRetainedBytes: Int = 4 * 1_024 * 1_024
    ) {
        precondition(maximumEventsPerSubscriber > 0)
        precondition(maximumBytesPerSubscriber > 0)
        precondition(maximumRetainedEvents > 0)
        precondition(maximumRetainedBytes > 0)
        self.maximumEventsPerSubscriber = maximumEventsPerSubscriber
        self.maximumBytesPerSubscriber = maximumBytesPerSubscriber
        self.maximumRetainedEvents = maximumRetainedEvents
        self.maximumRetainedBytes = maximumRetainedBytes
    }

    func activate(deviceID: DeviceID, trafficID: String) throws {
        guard !trafficID.isEmpty else {
            throw TrailError(code: .invalidArgument, message: "Network traffic ID must not be empty.")
        }
        let key = TrafficKey(deviceID: deviceID, trafficID: trafficID)
        trafficByKey[key] = Traffic()
    }

    func subscribe(deviceID: DeviceID, trafficID: String) throws -> Subscription {
        let key = TrafficKey(deviceID: deviceID, trafficID: trafficID)
        guard var traffic = trafficByKey[key], traffic.active else {
            throw TrailError(
                code: .targetNotFound,
                message: "The Network traffic is not active.",
                details: [.init(key: "trafficId", value: trafficID)]
            )
        }
        let id = UUID()
        // Snapshot and registration happen with no suspension in between, so no event is lost or
        // delivered twice between the retained replay and the live tail.
        let subscriber = NetworkEventSubscriber(
            maximumEvents: maximumEventsPerSubscriber,
            maximumBytes: maximumBytesPerSubscriber,
            replay: traffic.retainedEvents
        )
        traffic.subscribers[id] = subscriber
        trafficByKey[key] = traffic
        return Subscription(
            id: id,
            deviceID: deviceID,
            trafficID: trafficID,
            subscriber: subscriber
        )
    }

    func unsubscribe(_ subscription: Subscription, reason: NetworkEventStreamCloseReason) async {
        let key = TrafficKey(
            deviceID: subscription.deviceID,
            trafficID: subscription.trafficID
        )
        guard var traffic = trafficByKey[key] else {
            await subscription.subscriber.close(reason: reason)
            return
        }
        traffic.subscribers.removeValue(forKey: subscription.id)
        trafficByKey[key] = traffic
        await subscription.subscriber.close(reason: reason)
    }

    func publish(_ event: NetworkEvent, deviceID: DeviceID, trafficID: String) async throws {
        let key = TrafficKey(deviceID: deviceID, trafficID: trafficID)
        guard var traffic = trafficByKey[key], traffic.active else { return }
        let byteCount = try JSONEncoder().encode(event).count
        if byteCount <= maximumRetainedBytes {
            while traffic.retainedEvents.count >= maximumRetainedEvents
                || traffic.retainedBytes + byteCount > maximumRetainedBytes
            {
                guard !traffic.retainedEvents.isEmpty else { break }
                let removed = traffic.retainedEvents.removeFirst()
                traffic.retainedBytes -= removed.byteCount
                traffic.droppedRetainedEvents += 1
            }
            traffic.retainedEvents.append((event, byteCount))
            traffic.retainedBytes += byteCount
        } else {
            traffic.droppedRetainedEvents += 1
        }
        trafficByKey[key] = traffic
        for subscriber in traffic.subscribers.values {
            await subscriber.enqueue(event, byteCount: byteCount)
        }
    }

    func publishDropped(count: Int, deviceID: DeviceID, trafficID: String) async {
        guard count > 0 else { return }
        let key = TrafficKey(deviceID: deviceID, trafficID: trafficID)
        guard var traffic = trafficByKey[key] else { return }
        let (totalDropped, overflowed) = traffic.droppedRetainedEvents.addingReportingOverflow(count)
        traffic.droppedRetainedEvents = overflowed ? .max : totalDropped
        trafficByKey[key] = traffic
        for subscriber in traffic.subscribers.values {
            await subscriber.reportDropped(count)
        }
    }

    func closeTraffic(
        deviceID: DeviceID,
        trafficID: String,
        reason: NetworkEventStreamCloseReason
    ) async {
        let key = TrafficKey(deviceID: deviceID, trafficID: trafficID)
        guard var traffic = trafficByKey[key] else { return }
        traffic.active = false
        let subscribers = traffic.subscribers
        traffic.subscribers.removeAll(keepingCapacity: false)
        trafficByKey[key] = traffic
        for subscriber in subscribers.values {
            await subscriber.close(reason: reason)
        }
    }

    /// The device that owns a traffic. A traffic id identifies its device, so callers that only
    /// hold the traffic id (a flow query, a body read) need not name the device.
    func deviceID(owningTraffic trafficID: String) throws -> DeviceID {
        let owners = trafficByKey.keys.filter { $0.trafficID == trafficID }.map(\.deviceID)
        switch owners.count {
        case 1:
            return owners[0]
        case 0:
            throw TrailError(
                code: .targetNotFound,
                message: "The Network traffic has no retained flows.",
                details: [.init(key: "trafficId", value: trafficID)]
            )
        default:
            throw TrailError(
                code: .deviceAmbiguous,
                message: "More than one device retains this traffic id; pass the device.",
                details: [.init(key: "trafficId", value: trafficID)]
                    + owners.map { .init(key: "candidate", value: $0.rawValue) }
            )
        }
    }

    func retained(
        deviceID: DeviceID,
        trafficID: String
    ) throws -> (events: [NetworkEvent], droppedCount: Int, active: Bool) {
        let key = TrafficKey(deviceID: deviceID, trafficID: trafficID)
        guard let traffic = trafficByKey[key] else {
            throw TrailError(
                code: .targetNotFound,
                message: "The Network traffic has no retained flows.",
                details: [.init(key: "trafficId", value: trafficID)]
            )
        }
        return (
            traffic.retainedEvents.map(\.event),
            traffic.droppedRetainedEvents,
            traffic.active
        )
    }

    func shutdown() async {
        let active = trafficByKey
        trafficByKey.removeAll(keepingCapacity: false)
        for traffic in active.values {
            for subscriber in traffic.subscribers.values {
                await subscriber.close(reason: .daemonShutdown)
            }
        }
    }
}
