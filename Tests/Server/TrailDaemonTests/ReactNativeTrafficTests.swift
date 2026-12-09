import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailTools

/// A React Native target behind Metro: answers every call, scripts one fetch after
/// `Network.enable`, and can refuse the Network domain like a Hermes without network inspection.
actor FakeReactNativeTarget: CDPTransport {
    private var inbox: [String] = []
    private var waiter: CheckedContinuation<String, any Error>?
    private var dropped = false
    private let refuseNetwork: Bool
    private(set) var methods: [String] = []

    init(refuseNetwork: Bool = false) {
        self.refuseNetwork = refuseNetwork
    }

    func send(_ text: String) async throws {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        let id = object["id"] as! Int
        let method = object["method"] as! String
        methods.append(method)
        switch method {
        case "Network.enable" where refuseNetwork:
            push(#"{"id":\#(id),"error":{"code":-32601,"message":"Unsupported method 'Network.enable'"}}"#)
        case "Network.enable":
            push(#"{"id":\#(id),"result":{}}"#)
            push(#"{"method":"ReactNativeApplication.metadataUpdated","params":{"reactNativeVersion":"0.86.0"}}"#)
            push(#"{"method":"Network.requestWillBeSent","params":{"requestId":"2","timestamp":10.0,"wallTime":1793453674.4,"request":{"url":"https://httpbin.org/json","method":"GET","headers":{}}}}"#)
            push(#"{"method":"Network.responseReceived","params":{"requestId":"2","response":{"status":200,"headers":{"Content-Type":"application/json"},"mimeType":"application/json"}}}"#)
            push(#"{"method":"Network.loadingFinished","params":{"requestId":"2","timestamp":10.5}}"#)
        case "Network.getResponseBody":
            push(#"{"id":\#(id),"result":{"body":"{\"ok\":true}","base64Encoded":false}}"#)
        default:
            push(#"{"id":\#(id),"result":{}}"#)
        }
    }

    func receive() async throws -> String {
        if dropped { throw URLError(.networkConnectionLost) }
        if !inbox.isEmpty { return inbox.removeFirst() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async {
        dropped = true
        waiter?.resume(throwing: URLError(.networkConnectionLost))
        waiter = nil
    }

    private func push(_ frame: String) {
        if let waiter { self.waiter = nil; waiter.resume(returning: frame) } else { inbox.append(frame) }
    }
}

enum ReactNativeTrafficFixtures {
    static let endpoint = MetroEndpoint(port: 8081)

    static let target = MetroTarget(
        id: "4a97-1", title: "com.example.network (Traffic iPhone)", description: "React Native Bridgeless [C++ connection]",
        appID: "com.example.network", deviceName: "Traffic iPhone", logicalDeviceID: "4a97",
        webSocketDebuggerURL: "ws://127.0.0.1:8081/inspector/debug?device=4a97&page=1",
        capabilities: ReactNativeTargetCapabilities(supportsMultipleDebuggers: true, nativePageReloads: true)
    )

    static let connected: DaemonNetworkTrafficController.ReactNativeLocating = { _, _ in
        ReactNativeInspectorLocator.Located(
            status: ReactNativeStatus(
                state: .connected, metro: endpoint,
                target: ReactNativeStatusTarget(id: target.id, deviceName: target.deviceName,
                                                capabilities: target.capabilities, reactNativeVersion: nil)
            ),
            target: target
        )
    }

    /// A new target socket for every connection, like a Metro that is there for each traffic.
    static func freshSourceFactory() -> DaemonNetworkTrafficController.ReactNativeSourceFactory {
        { target, endpoint, store, sink, dropped, relocate in
            ReactNativeTrafficSource(
                target: target, endpoint: endpoint, artifactStore: store, eventSink: sink, droppedSink: dropped,
                logger: TrailLogger(.daemon, "tests"),
                connect: { _, _ in CDPConnection(transport: FakeReactNativeTarget()) },
                relocate: relocate
            )
        }
    }

    static func sourceFactory(_ fake: FakeReactNativeTarget) -> DaemonNetworkTrafficController.ReactNativeSourceFactory {
        { target, endpoint, store, sink, dropped, relocate in
            ReactNativeTrafficSource(
                target: target, endpoint: endpoint, artifactStore: store, eventSink: sink, droppedSink: dropped,
                logger: TrailLogger(.daemon, "tests"),
                connect: { _, _ in CDPConnection(transport: fake) },
                relocate: relocate
            )
        }
    }
}

extension DaemonNetworkTrafficControllerTests {
    @Test("A React Native app with Metro is read from its JavaScript: no proxy, flows with bodies")
    func reactNativeSource() async throws {
        let fake = FakeReactNativeTarget()
        let fixture = try Self.makeFixture(
            suffix: "react-native",
            locateReactNative: ReactNativeTrafficFixtures.connected,
            reactNativeSourceFactory: ReactNativeTrafficFixtures.sourceFactory(fake)
        )
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }

        // Subscribe before start would race the activation; the broker retains early events.
        let started = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(applicationID: "com.example.network", trafficID: "traffic-rn"),
            owner: Self.owner(suffix: "react-native"),
        )
        #expect(started.source == .javascript)
        #expect(started.lifecycle == .intercepting)
        #expect(started.mechanism == "react-native-inspector")
        #expect(started.proxy == nil)
        #expect(started.caInstalled == nil)
        #expect(started.requiresRelaunch == false)
        #expect(started.inspector?.endpoint == "127.0.0.1:8081")
        #expect(started.inspector?.targetID == "4a97-1")
        #expect(await fixture.provider.lastConfiguration() == nil)
        #expect(await fixture.proxy.startCount == 0)

        let subscription = try await fixture.broker.subscribe(deviceID: fixture.device.deviceID, trafficID: "traffic-rn")
        var kinds: [NetworkEventKind] = []
        var responseBody: NetworkBodySummary?
        while kinds.count < 3, let delivery = await subscription.subscriber.next() {
            if case let .event(event) = delivery {
                kinds.append(event.kind)
                if event.kind == .response { responseBody = event.body }
            }
        }
        #expect(kinds == [.request, .response, .timing])
        #expect(responseBody?.byteCount == 11)
        #expect(responseBody?.reference != nil)

        let refreshed = try await fixture.controller.state(deviceID: fixture.device.deviceID)
        #expect(refreshed.source == .javascript)
        #expect(refreshed.inspector?.reactNativeVersion == "0.86.0")

        await #expect(throws: TrailError.self) {
            try await fixture.controller.applyCondition(trafficID: "traffic-rn", condition: .unlimited)
        }

        let stopped = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        #expect(stopped.lifecycle == .off)
        #expect(await fixture.provider.clearCallCount() == 0)
        let session = try #require(await fixture.runtimeService.sessionSnapshots().first)
        #expect(session.refcount == 0)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("Picking another React Native app replaces the JavaScript traffic; nothing to stop on the device")
    func anotherAppReplacesJavaScriptTraffic() async throws {
        let fixture = try Self.makeFixture(
            suffix: "react-native-switch",
            locateReactNative: ReactNativeTrafficFixtures.connected,
            reactNativeSourceFactory: ReactNativeTrafficFixtures.freshSourceFactory()
        )
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }
        let owner = try Self.owner(suffix: "react-native-switch")

        let exampleApp = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(applicationID: "com.example.app", trafficID: nil),
            owner: owner,
        )
        #expect(exampleApp.source == .javascript)

        let sample = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(applicationID: "com.trail.sample", trafficID: nil),
            owner: owner,
        )
        #expect(sample.applicationID == "com.trail.sample")
        #expect(sample.source == .javascript)
        #expect(sample.trafficID != exampleApp.trafficID)
        #expect(await fixture.proxy.startCount == 0)

        _ = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("An app another debugger took is refused, never moved to the proxy")
    func displacedIsNotProxied() async throws {
        let displaced: DaemonNetworkTrafficController.ReactNativeLocating = { _, _ in
            ReactNativeInspectorLocator.Located(
                status: ReactNativeStatus(state: .displaced, metro: ReactNativeTrafficFixtures.endpoint),
                target: nil
            )
        }
        let fixture = try Self.makeFixture(
            suffix: "react-native-displaced",
            locateReactNative: displaced,
            reactNativeSourceFactory: ReactNativeTrafficFixtures.freshSourceFactory()
        )
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }

        do {
            _ = try await fixture.controller.start(
                deviceID: fixture.device.deviceID,
                request: NetworkTrafficStartRequest(applicationID: "com.example.app", trafficID: nil),
                owner: try Self.owner(suffix: "react-native-displaced"),
            )
            Issue.record("a displaced app starts no traffic")
        } catch let error as TrailError {
            #expect(error.details.contains(.init(key: "reason", value: "inspector_displaced")))
        }
        #expect(await fixture.proxy.startCount == 0)
        #expect(await fixture.provider.lastConfiguration() == nil)
        #expect(try await fixture.controller.state(deviceID: fixture.device.deviceID).lifecycle == .off)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("A React Native target that refuses the Network domain falls back to the proxy")
    func reactNativeRefusalFallsBackToProxy() async throws {
        let fixture = try Self.makeFixture(
            suffix: "react-native-refused",
            locateReactNative: ReactNativeTrafficFixtures.connected,
            reactNativeSourceFactory: ReactNativeTrafficFixtures.sourceFactory(FakeReactNativeTarget(refuseNetwork: true))
        )
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }

        let started = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(applicationID: "com.example.network", trafficID: "traffic-rn-refused"),
            owner: Self.owner(suffix: "react-native-refused"),
        )
        #expect(started.source == .proxy)
        #expect(started.proxy == "127.0.0.1:18888")
        #expect(await fixture.proxy.startCount == 1)
        _ = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("When the proxy also fails, the error still says React Native was refused first")
    func refusalSurvivesProxyFailure() async throws {
        let fixture = try Self.makeFixture(
            suffix: "react-native-both-fail",
            configureFailure: TrailError(code: .capabilityUnavailable, message: "The iOS hooks dylib is unavailable."),
            locateReactNative: ReactNativeTrafficFixtures.connected,
            reactNativeSourceFactory: ReactNativeTrafficFixtures.sourceFactory(FakeReactNativeTarget(refuseNetwork: true))
        )
        defer { Self.removeFixtureDirectory(fixture.dataDirectory) }
        do {
            _ = try await fixture.controller.start(
                deviceID: fixture.device.deviceID,
                request: NetworkTrafficStartRequest(applicationID: "com.example.network", trafficID: "traffic-rn-both"),
                owner: Self.owner(suffix: "react-native-both-fail"),
            )
            Issue.record("start should fail")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.message.contains("Unsupported method 'Network.enable'"))
            #expect(error.details.contains { $0.key == "reactNativeRefusal" })
        }
        _ = await fixture.runtimeService.shutdown()
    }
}
