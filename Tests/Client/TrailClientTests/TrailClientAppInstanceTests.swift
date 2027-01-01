import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("Local app instance wire")
struct TrailClientAppInstanceTests {
    @Test("The reply must honor the requested network, and says what a launch without a request got")
    func offline() async throws {
        let wire = OpenAPIWireClient(api: InstancesAPI())
        #expect(try await !wire.openAppInstance(build: "/Example.apk", foldable: true).instance.offline)
        #expect(try await wire.openAppInstance(build: "/Example.apk", foldable: true, offline: true).instance.offline)
        #expect(try await !wire.openAppInstance(build: "/Example.apk", foldable: true, offline: false).instance.offline)
        #expect(try GeneratedModelMapper.appInstance(InstancesAPI.instance).offline)
        // This engine never connects an iOS app.
        #expect(try await OpenAPIWireClient(api: InstancesAPI()).openAppInstance(build: "/Example.app").instance.offline)
        await #expect(throws: TrailClientError.self) {
            try await OpenAPIWireClient(api: InstancesAPI()).openAppInstance(build: "/Example.app", offline: false)
        }
    }

    @Test("A foldable is an explicit Android display profile with both read and change support")
    func instanceFoldable() async throws {
        let wire = OpenAPIWireClient(api: InstancesAPI())
        let opened = try await wire.openAppInstance(build: "/Example.apk", foldable: true)
        #expect(opened.instance.operations.contains("get_fold"))
        #expect(opened.instance.operations.contains("set_fold"))
        #expect(opened.instance.platform == .android)
        var invalid = InstancesAPI.instance
        invalid.operations += ["get_fold", "set_fold"]
        #expect(throws: (any Error).self) { try GeneratedModelMapper.appInstance(invalid) }
        invalid.platform = .android
        invalid.deviceId = opened.instance.deviceID
        invalid.operations.removeLast()
        #expect(throws: (any Error).self) { try GeneratedModelMapper.appInstance(invalid) }
    }

    @Test("Metro is an explicit iOS grant on a single verified port")
    func instanceMetro() async throws {
        let api = InstancesAPI()
        let wire = OpenAPIWireClient(api: api)
        let opened = try await wire.openAppInstance(build: "/Example.app", loopbackPort: 4001, metro: true)
        #expect(opened.instance.operations.contains("get_react_native"))
        #expect(opened.instance.loopbackPort == 4001)
        var invalid = InstancesAPI.instance
        invalid.operations.append("get_react_native")
        #expect(throws: (any Error).self) { try GeneratedModelMapper.appInstance(invalid) }
    }

    @Test("App connectivity is distinct from shaping the network through a proxy")
    func appConnectivityScope() throws {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "test")
        for profile in [NetworkConditionProfile.unlimited, .offline] {
            let condition = try NetworkCondition.preset(profile)
            let value = try NetworkConditionState(
                trafficID: "traffic", condition: condition, generation: 1,
                appConnectivityOnly: true, metadata: metadata
            )
            let json = try JSONEncoder().encode(value)
            #expect(try JSONDecoder().decode(NetworkConditionState.self, from: json) == value)
        }
        let wifi = try NetworkCondition.preset(.wifi)
        let proxy = try NetworkConditionState(trafficID: "proxy", condition: wifi, generation: 2, metadata: metadata)
        let legacy = try JSONEncoder().encode(proxy)
        #expect(try JSONDecoder().decode(NetworkConditionState.self, from: legacy).appConnectivityOnly == nil)
        #expect(throws: (any Error).self) {
            try NetworkConditionState(
                trafficID: "instance", condition: wifi, generation: 2,
                appConnectivityOnly: true, metadata: metadata
            )
        }
    }

    @Test("A test signal carries the app recording count while existing inputs can omit it")
    func simulatedMicrophoneWire() throws {
        let json = Data(#"{"deviceId":"ios:example","applicationId":"com.example.app","source":"testSignal","supportedSources":[],"injecting":true,"completedRecordings":2,"pending":false,"permission":"unavailable","history":[],"inputs":[]}"#.utf8)
        let value = try JSONDecoder().decode(MicrophoneState.self, from: json)
        #expect(value.completedRecordings == 2)
        #expect(value.injecting)
        #expect(value.inputs.isEmpty)
        #expect(value.selection == nil)
        let legacy = MicrophoneState(
            deviceID: "ios:example", supportedSources: ["host"], source: "off",
            injecting: false, pending: false, permission: "notDetermined", history: []
        )
        let data = try JSONEncoder().encode(legacy)
        #expect(try JSONDecoder().decode(MicrophoneState.self, from: data).completedRecordings == nil)
        #expect(ToolCapabilityID(rawValue: "microphone") == .microphone)
    }

    @Test("Test camera text belongs to the request and is bounded in UTF-8 bytes")
    func syntheticCameraWire() throws {
        let red = try CameraSource(kind: .red)
        let value = try CameraSourceSelection(
            source: red, applicationID: "com.example.app", qr: String(repeating: "é", count: 128)
        )
        let encoded = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(CameraSourceSelection.self, from: encoded) == value)
        for text in ["", "invalid\u{0}", String(repeating: "é", count: 129)] {
            #expect(throws: TrailClientError.self) {
                try CameraSourceSelection(source: red, applicationID: "com.example.app", qr: text)
            }
        }
        #expect(throws: TrailClientError.self) { try CameraSource(kind: .blue, mirror: true) }
        #expect(throws: TrailClientError.self) { try CameraSource(kind: .pattern, path: "/tmp/image.png") }
        #expect(throws: TrailClientError.self) {
            try CameraSourceSelection(source: CameraSource(kind: .pattern), applicationID: "com.example.app", qr: "test")
        }
        let state = CameraRuntimeSnapshot(state: .active, hasQRCode: true, activeSource: red)
        let data = try JSONEncoder().encode(state)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["hasQrCode"] as? Bool == true)
        #expect(object["qr"] == nil)
        #expect(try JSONDecoder().decode(CameraRuntimeSnapshot.self, from: data) == state)
    }

    @Test("The opening reply, the list and the pushed snapshot identify the same app")
    func openListObserveDiscard() async throws {
        let api = InstancesAPI()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)
        let opened = try await wire.openAppInstance(build: "/Example App.app")
        #expect(await api.build == "/Example App.app")
        let listed = try await wire.appInstances()
        #expect(listed.instances == [opened.instance])
        let topic = TrailObservationTopic<AppInstanceList>.instances
        #expect(topic.name == "instances")
        #expect(topic.deviceID == nil)
        let payload = try JSONEncoder().encode(["value": await api.snapshot()])
        #expect(try topic.decode(payload, .value) == listed)
        #expect(opened.instance.operations == ["snapshot", "tap"])
        let result = try await TrailCallConfirmation.$isConfirmed.withValue(true) {
            try await wire.discardAppInstance(deviceID: opened.instance.deviceID)
        }
        #expect(result.instances.isEmpty)
        #expect(await api.discarded == opened.instance.deviceID)
        #expect(!TrailCallConfirmation.isConfirmed)
    }

    @Test("A mismatched platform, a system device or a duplicate cannot become an instance")
    func invalidTarget() throws {
        for id in ["ios-simulator:example", "android-instance:" + String(repeating: "a", count: 32),
                   "ios-instance:a", "ios-instance:" + String(repeating: "X", count: 32)] {
            var invalid = InstancesAPI.instance
            invalid.deviceId = id
            #expect(throws: TrailClientError.self) { try GeneratedModelMapper.appInstance(invalid) }
        }
        let duplicate = Components.Schemas.AppInstancesResponse(
            instances: [InstancesAPI.instance, InstancesAPI.instance], metadata: InstancesAPI.metadata
        )
        #expect(throws: TrailClientError.self) { try GeneratedModelMapper.appInstanceList(duplicate) }
    }

    @Test("An instance clock is optional, local to iOS and constrained to a supported status area")
    func statusClock() throws {
        var value = InstancesAPI.instance
        #expect(try GeneratedModelMapper.appInstance(value).statusBar == nil)
        value.statusBar = .init(time: "9:04", style: "light", tablet: false, height: 20, screenWidth: 375, screenHeight: 667)
        #expect(try GeneratedModelMapper.appInstance(value).statusBar?.time == "9:04")
        for time in ["00:0", "24:00", "12:60", "00:00\n", "０:00", "9:04 PM"] {
            value.statusBar?.time = time
            #expect(throws: TrailClientError.self) { try GeneratedModelMapper.appInstance(value) }
        }
        value.statusBar?.time = "23:59"
        value.statusBar?.screenHeight = 300
        #expect(throws: TrailClientError.self) { try GeneratedModelMapper.appInstance(value) }
        value.statusBar?.tablet = true
        #expect(try GeneratedModelMapper.appInstance(value).statusBar?.style == .light)
    }

    @Test("App audio is optional and independent of the offline network policy")
    func soundPreference() async throws {
        let api = InstancesAPI()
        let wire = OpenAPIWireClient(api: api)
        for preference: Bool? in [nil, true, false] {
            let opened = try await wire.openAppInstance(build: "/Example.app", deviceSound: preference)
            #expect(opened.instance.deviceSound == preference)
            #expect(opened.instance.loopbackPort == nil)
            #expect(try await wire.appInstances().instances == [opened.instance])
        }
    }

    @Test("An offline app instance reports the exact port selected at launch")
    func loopbackPort() async throws {
        let api = InstancesAPI()
        let wire = OpenAPIWireClient(api: api)
        let opened = try await wire.openAppInstance(build: "/Example.app", loopbackPort: 4001)
        #expect(opened.instance.loopbackPort == 4001)
        #expect(!opened.instance.operations.contains("get_react_native"))
        #expect(try await wire.appInstances().instances == [opened.instance])
        var invalid = InstancesAPI.instance
        for value in [-1, 0, 65536] {
            invalid.loopbackPort = value
            #expect(throws: TrailClientError.self) { try GeneratedModelMapper.appInstance(invalid) }
        }
        var android = InstancesAPI.instance
        android.loopbackPort = 4001
        android.platform = .android
        android.engine = "apksim"
        android.deviceId = "android-instance:" + String(repeating: "a", count: 32)
        #expect(try GeneratedModelMapper.appInstance(android).loopbackPort == 4001)
    }

    @Test("A discard that still lists the requested target is not success")
    func incompleteDiscard() async throws {
        let api = InstancesAPI()
        let wire = OpenAPIWireClient(api: api)
        await #expect(throws: TrailClientError.self) {
            _ = try await wire.discardAppInstance(deviceID: InstancesAPI.instance.deviceId)
        }
    }
}

private struct UnexpectedAppInstanceCall: Error {}

extension APIProtocol {
    func listInstances(_ input: Operations.ListInstances.Input) async throws -> Operations.ListInstances.Output {
        throw UnexpectedAppInstanceCall()
    }

    func openInstance(_ input: Operations.OpenInstance.Input) async throws -> Operations.OpenInstance.Output {
        throw UnexpectedAppInstanceCall()
    }

    func discardInstance(_ input: Operations.DiscardInstance.Input) async throws -> Operations.DiscardInstance.Output {
        throw UnexpectedAppInstanceCall()
    }
}

extension TrailClientWire {
    func appInstances() async throws -> AppInstanceList { throw UnexpectedAppInstanceCall() }
    func openAppInstance(build: String, loopbackPort: UInt16?, deviceSound: Bool?, metro: Bool, foldable: Bool, offline: Bool?) async throws -> AppInstanceReceipt { throw UnexpectedAppInstanceCall() }
    func discardAppInstance(deviceID: String) async throws -> AppInstanceList { throw UnexpectedAppInstanceCall() }
}

private actor InstancesAPI: APIProtocol {
    static var metadata: Components.Schemas.ResponseMetadata {
        .init(
            protocolVersion: .init(major: Int(TrailProtocolVersion.current.major), minor: Int(TrailProtocolVersion.current.minor)),
            correlationId: "corr-instance"
        )
    }

    static var instance: Components.Schemas.AppInstance {
        .init(
            deviceId: "ios-instance:" + String(repeating: "a", count: 32),
            applicationId: "com.example.app", platform: .ios, engine: "appsim", version: "1",
            state: .ready, offline: true, operations: ["snapshot", "tap"]
        )
    }

    private var opened = InstancesAPI.instance
    private(set) var build: String?
    private(set) var discarded: String?

    func snapshot() -> Components.Schemas.AppInstancesResponse {
        .init(instances: discarded == nil ? [opened] : [], metadata: Self.metadata)
    }

    func listInstances(_ input: Operations.ListInstances.Input) async throws -> Operations.ListInstances.Output {
        .ok(.init(headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description), body: .json(snapshot())))
    }

    func openInstance(_ input: Operations.OpenInstance.Input) async throws -> Operations.OpenInstance.Output {
        switch input.body {
        case let .json(body):
            build = body.build
            opened.loopbackPort = body.loopbackPort
            opened.deviceSound = body.deviceSound
            // This engine never connects an iOS app, whatever was asked for.
            if body.foldable == true {
                opened.deviceId = "android-instance:" + String(repeating: "a", count: 32)
                opened.platform = .android
                opened.engine = "apksim"
                opened.operations = ["snapshot", "tap", "get_fold", "set_fold"]
            }
            if body.metro == true { opened.operations.append("get_react_native") }
            // The iOS engine never connects the app, whatever was asked for.
            opened.offline = body.offline == true || opened.platform == .ios
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(instance: opened, metadata: Self.metadata))
        ))
    }

    func discardInstance(_ input: Operations.DiscardInstance.Input) async throws -> Operations.DiscardInstance.Output {
        if TrailCallConfirmation.isConfirmed {
            switch input.body {
            case let .json(body): discarded = body.deviceId
            }
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description), body: .json(snapshot())
        ))
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        throw UnexpectedAppInstanceCall()
    }
    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        throw UnexpectedAppInstanceCall()
    }
    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        throw UnexpectedAppInstanceCall()
    }
    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        throw UnexpectedAppInstanceCall()
    }
    func captureScreenImage(_ input: Operations.CaptureScreenImage.Input) async throws -> Operations.CaptureScreenImage.Output {
        throw UnexpectedAppInstanceCall()
    }
    func capturePerceptionSnapshot(_ input: Operations.CapturePerceptionSnapshot.Input) async throws -> Operations.CapturePerceptionSnapshot.Output {
        throw UnexpectedAppInstanceCall()
    }
    func performInputAction(_ input: Operations.PerformInputAction.Input) async throws -> Operations.PerformInputAction.Output {
        throw UnexpectedAppInstanceCall()
    }
    func waitForSynchronization(_ input: Operations.WaitForSynchronization.Input) async throws -> Operations.WaitForSynchronization.Output {
        throw UnexpectedAppInstanceCall()
    }
    func shutdownDaemon(_ input: Operations.ShutdownDaemon.Input) async throws -> Operations.ShutdownDaemon.Output {
        throw UnexpectedAppInstanceCall()
    }
    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        throw UnexpectedAppInstanceCall()
    }
}
