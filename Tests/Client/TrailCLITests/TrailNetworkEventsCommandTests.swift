import Foundation
import Synchronization
import Testing
@testable import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Network events")
struct TrailNetworkEventsCommandTests {
    @Test("events gives explicit device precedence and emits camelCase NDJSON")
    func explicitDeviceAndJSON() async throws {
        let event = try NetworkEvent.request(
            flowID: "flow-01",
            observedAt: "2026-08-02T12:00:00Z",
            method: "GET",
            url: "https://example.test/api",
            headers: ["accept": ["application/json"]]
        )
        let backend = NetworkEventsBackend(
            devices: networkEventDevices("ios:explicit", "ios:environment"),
            events: [
                .event(sequence: 2, networkEvent: event),
                .dropped(sequence: 3, count: 4),
                .closed(sequence: 4, reason: .trafficStopped),
            ]
        )

        try await TrailCommand.execute(
            arguments: [
                "network", "events", "--device", "ios:explicit",
                "--traffic", "traffic-01", "--json",
            ],
            environment: backend.environment(variables: ["TRAIL_DEVICE": "ios:environment"])
        )

        #expect(backend.calls == ["open:ios:explicit:traffic-01", "close"])
        let lines = backend.streamOutput.split(separator: "\n")
        #expect(lines.count == 4)
        let opened = try networkEventsJSONObject(String(lines[0]))
        #expect(opened["type"] as? String == "network.events.opened")
        let openedData = try #require(opened["data"] as? [String: Any])
        #expect(openedData["deviceId"] as? String == "ios:explicit")
        #expect(openedData["trafficId"] as? String == "traffic-01")
        #expect(openedData["streamId"] as? String == "network-stream")

        let traffic = try networkEventsJSONObject(String(lines[1]))
        #expect(traffic["type"] as? String == "network.events.event")
        #expect(traffic["sequence"] as? Int == 2)
        let trafficData = try #require(traffic["data"] as? [String: Any])
        #expect(trafficData["flowId"] as? String == "flow-01")
        #expect(trafficData["observedAt"] as? String == "2026-08-02T12:00:00Z")

        let dropped = try networkEventsJSONObject(String(lines[2]))
        #expect(dropped["type"] as? String == "network.events.dropped")
        let droppedData = try #require(dropped["data"] as? [String: Any])
        #expect(droppedData["count"] as? Int == 4)
        let closed = try networkEventsJSONObject(String(lines[3]))
        #expect(closed["type"] as? String == "network.events.closed")
        #expect(backend.standardError.isEmpty)
    }

    @Test("interrupt closes the live stream exactly once")
    func interruptCloses() async throws {
        let backend = NetworkEventsBackend(
            devices: networkEventDevices("ios:sole"),
            events: [],
            finishEventsOnOpen: false
        )

        try await TrailCommand.execute(
            arguments: ["network", "events", "--traffic", "traffic-interrupt"],
            environment: backend.environment()
        )

        #expect(backend.calls == ["open:@started:traffic-interrupt", "close"])
        #expect(backend.streamOutput.contains("Network events opened for @started"))
        #expect(backend.standardError.isEmpty)
    }
}

private final class NetworkEventsBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var streamOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    private let devicesValue: DeviceList
    private let eventsValue: [NetworkEventStreamEvent]
    private let finishEventsOnOpen: Bool

    init(
        devices: DeviceList,
        events: [NetworkEventStreamEvent],
        finishEventsOnOpen: Bool = true
    ) {
        devicesValue = devices
        eventsValue = events
        self.finishEventsOnOpen = finishEventsOnOpen
    }

    var calls: [String] { state.withLock { $0.calls } }
    var streamOutput: String { state.withLock { $0.streamOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func environment(variables: [String: String] = [:]) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw networkEventsUnexpectedOperation() },
            shutdownDaemon: { throw networkEventsUnexpectedOperation() },
            devices: {
                self.state.withLock { $0.calls.append("devices") }
                return self.devicesValue
            },
            sessions: { throw networkEventsUnexpectedOperation() },
            probeSession: { _ in throw networkEventsUnexpectedOperation() },
            openNetworkEvents: { deviceID, trafficID in
                self.state.withLock { $0.calls.append("open:\(deviceID):\(trafficID)") }
                let opened = NetworkEventStreamOpened(
                    streamID: "network-stream",
                    deviceID: deviceID,
                    sessionID: "network-session",
                    generation: 1,
                    trafficID: trafficID
                )
                let (events, continuation) = AsyncThrowingStream<
                    NetworkEventStreamEvent,
                    any Error
                >.makeStream()
                for event in self.eventsValue { continuation.yield(event) }
                if self.finishEventsOnOpen { continuation.finish() }
                return TrailCommandNetworkEventStream(
                    opened: opened,
                    consumeEvents: { handler in
                        for try await event in events { try handler(event) }
                    },
                    close: {
                        self.state.withLock { $0.calls.append("close") }
                        continuation.finish()
                    }
                )
            },
            openSessionHold: { _ in throw networkEventsUnexpectedOperation() },
            waitForInterrupt: {},
            writeStreamOutput: { value in
                self.state.withLock { $0.streamOutput += value }
            },
            writeStandardOutput: { _ in },
            writeStandardError: { value in
                self.state.withLock { $0.standardError += value }
            }
        )
    }
}

private func networkEventDevices(_ identifiers: String...) -> DeviceList {
    DeviceList(
        devices: identifiers.map { identifier in
            DeviceDescriptor(
                deviceID: identifier,
                reference: identifier,
                platform: .ios,
                environment: .simulator,
                name: identifier,
                runtime: "iOS 27.2",
                observedState: .started,
                bootIdentity: "boot-\(identifier)",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        },
        diagnostics: [],
        metadata: ResponseMetadata(
            protocolVersion: .init(major: 0, minor: 1),
            correlationID: "corr-network-events"
        )
    )
}

private func networkEventsJSONObject(_ line: String) throws -> [String: Any] {
    let data = try #require(line.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func networkEventsUnexpectedOperation() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Network events CLI operation.")
}
