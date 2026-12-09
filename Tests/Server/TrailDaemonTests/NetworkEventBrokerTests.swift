import Foundation
import Testing
import TrailRuntime
import TrailTools
@testable import TrailDaemon

@Suite("Network event broker")
struct NetworkEventBrokerTests {
    @Test("overflow reports the exact drop count before retained events")
    func boundedOverflow() async throws {
        let deviceID = try Self.deviceID("bounded")
        let broker = NetworkEventBroker(
            maximumEventsPerSubscriber: 2,
            maximumBytesPerSubscriber: 1_024 * 1_024
        )
        try await broker.activate(deviceID: deviceID, trafficID: "traffic-bounded")
        let subscription = try await broker.subscribe(
            deviceID: deviceID,
            trafficID: "traffic-bounded"
        )
        let first = try Self.event(index: 1)
        let second = try Self.event(index: 2)
        let third = try Self.event(index: 3)

        try await broker.publish(first, deviceID: deviceID, trafficID: "traffic-bounded")
        try await broker.publish(second, deviceID: deviceID, trafficID: "traffic-bounded")
        try await broker.publish(third, deviceID: deviceID, trafficID: "traffic-bounded")

        #expect(await subscription.subscriber.next() == .dropped(1))
        #expect(await subscription.subscriber.next() == .event(second))
        #expect(await subscription.subscriber.next() == .event(third))

        await broker.closeTraffic(
            deviceID: deviceID,
            trafficID: "traffic-bounded",
            reason: .trafficStopped
        )
        #expect(await subscription.subscriber.next() == .closed(.trafficStopped))
        #expect(await subscription.subscriber.next() == nil)
    }

    @Test("a late subscriber gets the retained events first, then the live tail, in order (B6)")
    func lateSubscriberReplaysRetained() async throws {
        let deviceID = try Self.deviceID("replay")
        // A per-subscriber bound smaller than the replay: the replay still arrives whole.
        let broker = NetworkEventBroker(
            maximumEventsPerSubscriber: 1,
            maximumBytesPerSubscriber: 1_024 * 1_024
        )
        try await broker.activate(deviceID: deviceID, trafficID: "traffic-replay")
        let first = try Self.event(index: 1)
        let second = try Self.event(index: 2)
        let third = try Self.event(index: 3)
        try await broker.publish(first, deviceID: deviceID, trafficID: "traffic-replay")
        try await broker.publish(second, deviceID: deviceID, trafficID: "traffic-replay")

        let subscription = try await broker.subscribe(
            deviceID: deviceID,
            trafficID: "traffic-replay"
        )
        #expect(await subscription.subscriber.next() == .event(first))
        try await broker.publish(third, deviceID: deviceID, trafficID: "traffic-replay")
        #expect(await subscription.subscriber.next() == .event(second))
        #expect(await subscription.subscriber.next() == .event(third))

        await broker.unsubscribe(subscription, reason: .clientRequest)
        #expect(await subscription.subscriber.next() == .closed(.clientRequest))
    }

    @Test("an event larger than the byte budget becomes a drop without escaping the bound")
    func oversizedEvent() async throws {
        let deviceID = try Self.deviceID("bytes")
        let broker = NetworkEventBroker(
            maximumEventsPerSubscriber: 4,
            maximumBytesPerSubscriber: 1
        )
        try await broker.activate(deviceID: deviceID, trafficID: "traffic-bytes")
        let subscription = try await broker.subscribe(
            deviceID: deviceID,
            trafficID: "traffic-bytes"
        )

        try await broker.publish(
            try Self.event(index: 1),
            deviceID: deviceID,
            trafficID: "traffic-bytes"
        )
        #expect(await subscription.subscriber.next() == .dropped(1))

        await broker.unsubscribe(subscription, reason: .clientRequest)
        #expect(await subscription.subscriber.next() == .closed(.clientRequest))
        #expect(await subscription.subscriber.next() == nil)
    }

    @Test("shutdown terminates every subscriber and rejects subscriptions to removed traffic")
    func shutdownIsTerminal() async throws {
        let deviceID = try Self.deviceID("shutdown")
        let broker = NetworkEventBroker()
        try await broker.activate(deviceID: deviceID, trafficID: "traffic-shutdown")
        let first = try await broker.subscribe(deviceID: deviceID, trafficID: "traffic-shutdown")
        let second = try await broker.subscribe(deviceID: deviceID, trafficID: "traffic-shutdown")

        await broker.shutdown()

        #expect(await first.subscriber.next() == .closed(.daemonShutdown))
        #expect(await second.subscriber.next() == .closed(.daemonShutdown))
        await #expect(throws: TrailError.self) {
            _ = try await broker.subscribe(deviceID: deviceID, trafficID: "traffic-shutdown")
        }
    }

    @Test("the same traffic ID on two devices never crosses event delivery")
    func trafficIdentityIncludesDevice() async throws {
        let firstDevice = try Self.deviceID("first")
        let secondDevice = try Self.deviceID("second")
        let broker = NetworkEventBroker()
        try await broker.activate(deviceID: firstDevice, trafficID: "shared-traffic")
        try await broker.activate(deviceID: secondDevice, trafficID: "shared-traffic")
        let first = try await broker.subscribe(
            deviceID: firstDevice,
            trafficID: "shared-traffic"
        )
        let second = try await broker.subscribe(
            deviceID: secondDevice,
            trafficID: "shared-traffic"
        )
        let firstEvent = try Self.event(index: 1)
        let secondEvent = try Self.event(index: 2)

        try await broker.publish(
            firstEvent,
            deviceID: firstDevice,
            trafficID: "shared-traffic"
        )
        try await broker.publish(
            secondEvent,
            deviceID: secondDevice,
            trafficID: "shared-traffic"
        )
        await broker.closeTraffic(
            deviceID: firstDevice,
            trafficID: "shared-traffic",
            reason: .trafficStopped
        )
        await broker.closeTraffic(
            deviceID: secondDevice,
            trafficID: "shared-traffic",
            reason: .trafficStopped
        )

        #expect(await first.subscriber.next() == .event(firstEvent))
        #expect(await first.subscriber.next() == .closed(.trafficStopped))
        #expect(await second.subscriber.next() == .event(secondEvent))
        #expect(await second.subscriber.next() == .closed(.trafficStopped))
    }

    @Test("retention is bounded, survives traffic stop, and query projection omits headers")
    func retainedQueries() async throws {
        let deviceID = try Self.deviceID("retained")
        let broker = NetworkEventBroker(
            maximumRetainedEvents: 2,
            maximumRetainedBytes: 1_024 * 1_024
        )
        try await broker.activate(deviceID: deviceID, trafficID: "traffic-retained")
        let secret = "bearer-private"
        let request = try NetworkEvent.request(
            flowID: "flow-final",
            observedAt: "2026-08-02T12:00:01Z",
            monotonicNanoseconds: 1,
            method: "POST",
            url: "https://user:password@example.test/final?token=private#fragment",
            headers: ["authorization": [secret]],
            body: NetworkBodySummary(
                byteCount: 12,
                capturedByteCount: 12,
                truncated: false,
                contentType: "application/json"
            )
        )
        let response = try NetworkEvent.response(
            flowID: "flow-final",
            observedAt: "2026-08-02T12:00:02Z",
            monotonicNanoseconds: 2,
            status: 201,
            headers: ["set-cookie": [secret]]
        )
        try await broker.publish(try Self.event(index: 0), deviceID: deviceID, trafficID: "traffic-retained")
        try await broker.publish(request, deviceID: deviceID, trafficID: "traffic-retained")
        try await broker.publish(response, deviceID: deviceID, trafficID: "traffic-retained")
        await broker.publishDropped(count: 2, deviceID: deviceID, trafficID: "traffic-retained")
        await broker.closeTraffic(
            deviceID: deviceID,
            trafficID: "traffic-retained",
            reason: .trafficStopped
        )

        let retained = try await broker.retained(
            deviceID: deviceID,
            trafficID: "traffic-retained"
        )
        #expect(retained.events == [request, response])
        #expect(retained.droppedCount == 3)
        #expect(retained.active == false)

        let detail = try DaemonWireMapper.networkFlowQueryResponse(
            deviceID: deviceID,
            trafficID: "traffic-retained",
            operation: .detail,
            flowID: "flow-final",
            limit: 20,
            retained: retained,
            correlationID: "corr-retained",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(detail.flows.first?.method == "POST")
        #expect(detail.flows.first?.status == 201)
        #expect(detail.events.count == 2)
        let wire = String(decoding: try JSONEncoder().encode(detail), as: UTF8.self)
        #expect(!wire.contains(secret))
        #expect(!wire.contains("password"))
        #expect(!wire.contains("token"))
        #expect(!wire.contains("fragment"))
        #expect(!wire.lowercased().contains("authorization"))
        #expect(!wire.lowercased().contains("set-cookie"))
    }

    private static func event(index: Int) throws -> NetworkEvent {
        try .request(
            flowID: "flow-\(index)",
            observedAt: "2026-08-02T12:00:0\(index)Z",
            monotonicNanoseconds: UInt64(index),
            method: "GET",
            url: "https://example.test/\(index)",
            headers: ["accept": ["application/json"]]
        )
    }

    private static func deviceID(_ suffix: String) throws -> DeviceID {
        try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "broker-\(suffix)")
    }
}
