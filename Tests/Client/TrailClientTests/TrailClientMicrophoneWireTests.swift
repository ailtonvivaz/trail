import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient microphone wire")
struct TrailClientMicrophoneWireTests {
    @Test("A read returns the resolved device and why it cannot accept audio")
    func unsupportedDevice() async throws {
        let wire = OpenAPIWireClient(api: MicrophoneAPIStub())
        let result = try await wire.microphone(deviceID: "@started", clientKind: .test, clientInstanceID: "test-read")
        #expect(result == MicrophoneState(
            deviceID: "android-device:TESTSERIAL01",
            supportedSources: [],
            unsupportedReason: "physicalDevice",
            source: "unsupported",
            injecting: false,
            pending: false,
            permission: "unavailable",
            history: []
        ))
    }

    @Test("Speech selection preserves the target, voice and language and returns the topic's state")
    func speechSelection() async throws {
        let api = MicrophoneAPIStub()
        let wire = OpenAPIWireClient(api: api)
        let state = try await wire.setMicrophone(
            MicrophoneSelection(
                source: "speech", applicationID: "com.example.app", text: "Olá", voice: "test-voice", language: "pt-BR"
            ),
            deviceID: "@started",
            clientKind: .cli,
            clientInstanceID: "test-set"
        )
        let expected = MicrophoneState(
            deviceID: "ios:example",
            supportedSources: ["silence", "speech"],
            source: "speech",
            applicationID: "com.example.app",
            injecting: true,
            pending: false,
            permission: "denied",
            history: [.init(source: "speech", kind: "started", timestamp: 10.25, text: "Olá")],
            level: 0.25
        )
        #expect(state == expected)
        let input = try #require(await api.selection)
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let request: Components.Schemas.MicrophoneSetSourceRequest = switch input.body {
        case let .json(body): body
        }
        #expect(request == Components.Schemas.MicrophoneSetSourceRequest(
            deviceId: "@started",
            clientKind: .cli,
            clientInstanceId: "test-set",
            source: "speech",
            applicationId: "com.example.app",
            text: "Olá",
            voice: "test-voice",
            language: "pt-BR"
        ))

        let topic = TrailObservationTopic<MicrophoneState>.microphone(deviceID: "ios:example")
        let message = try JSONEncoder().encode(["value": expected])
        #expect(topic.name == "microphone")
        #expect(topic.deviceID == expected.deviceID)
        #expect(try topic.decode(message, .value) == expected)
    }

    @Test("The microphone topic rejects levels outside the normalized range", arguments: [-0.01, 1.01])
    func invalidLevel(level: Double) throws {
        let topic = TrailObservationTopic<MicrophoneState>.microphone(deviceID: "ios:example")
        let message = Data("""
        {"value":{"deviceId":"ios:example","supportedSources":["file"],"source":"file",
        "injecting":true,"pending":false,"permission":"denied","history":[],"level":\(level)}}
        """.utf8)
        #expect(throws: TrailClientError(code: .protocolMismatch, message: "The daemon returned an invalid microphone level.")) {
            try topic.decode(message, .value)
        }
    }

    @Test("The driver status maps every wire value and sends the caller's identity")
    func driverStatus() async throws {
        let api = MicrophoneAPIStub(driverStatus: .notLoaded)
        let wire = OpenAPIWireClient(api: api)
        let state = try await wire.microphoneDriver(clientKind: .cli, clientInstanceID: "test-driver")
        #expect(state == MicrophoneDriverState(status: .notLoaded))
        let input = try #require(await api.driverRead)
        let request: Components.Schemas.MicrophoneDriverRequest = switch input.body {
        case let .json(body): body
        }
        #expect(request == .init(clientKind: .cli, clientInstanceId: "test-driver"))
        let wireValues = Components.Schemas.MicrophoneDriverState.StatusPayload.allCases.map(\.rawValue)
        #expect(wireValues == MicrophoneDriverState.Status.allCases.map(\.rawValue))
    }

    @Test("Install and remove send their action and restart choice, and return the state after the change")
    func driverChange() async throws {
        let api = MicrophoneAPIStub(driverStatus: .installed)
        let wire = OpenAPIWireClient(api: api)
        let installed = try await wire.changeMicrophoneDriver(
            .install, restartSimulators: true, confirmedSimulatorIDs: ["ios-simulator:A"],
            clientKind: .cli, clientInstanceID: "test-install"
        )
        let simulator = MicrophoneDriverState.Simulator(deviceID: "ios-simulator:A", name: "iPhone A")
        #expect(installed == MicrophoneDriverState(
            status: .installed, openSimulators: [simulator], simulatorsWithoutSound: [simulator]
        ))
        _ = try await wire.changeMicrophoneDriver(
            .remove, restartSimulators: false, clientKind: .cli, clientInstanceID: "test-remove"
        )
        #expect(await api.driverActions == [.install, .remove])
        #expect(await api.driverRestarts == [true, nil])
        #expect(await api.driverConfirmations == [["ios-simulator:A"], nil])
    }

    @Test("Saving a loop returns its assigned identifier and the same collection the app observes")
    func savePreset() async throws {
        let api = MicrophoneAPIStub()
        let wire = OpenAPIWireClient(api: api)
        let selection = MicrophoneSelection(
            source: "file", applicationID: "com.example.app", path: "/tmp/test.wav", loop: true
        )
        let result = try await wire.saveMicrophonePreset(.init(name: "Loop", selection: selection))
        let expected = MicrophonePresetCollection(
            applicationID: "com.example.app",
            presets: [.init(id: "preset-1", name: "Loop", selection: selection)]
        )
        #expect(result == expected)
        #expect(await api.saved == Components.Schemas.MicrophonePreset(
            id: "",
            name: "Loop",
            selection: .init(source: "file", applicationId: "com.example.app", path: "/tmp/test.wav", loop: true),
            pinned: true
        ))
        let topic = TrailObservationTopic<MicrophonePresetCollection>.microphonePresets(applicationID: "com.example.app")
        let message = try JSONEncoder().encode(["value": expected])
        #expect(topic.name == "microphonePresets")
        #expect(topic.deviceID == nil)
        #expect(topic.parameters == ["applicationId": "com.example.app"])
        #expect(try topic.decode(message, .value) == expected)
    }

    @Test("An app cannot receive another app's microphone presets")
    func wrongPresetTarget() throws {
        let topic = TrailObservationTopic<MicrophonePresetCollection>.microphonePresets(applicationID: "com.example.app")
        let message = Data("""
        {"value":{"applicationId":"com.example.app","presets":[{"id":"preset-1","name":"Greeting",
        "selection":{"source":"speech","applicationId":"com.example.other","text":"Hello"}}]}}
        """.utf8)
        #expect(throws: TrailClientError(
            code: .protocolMismatch, message: "The daemon returned microphone presets for another app."
        )) {
            try topic.decode(message, .value)
        }
    }

    @Test("A finished file injection keeps its duration and file name after the source returns to silence")
    func completedFile() throws {
        let message = Data("""
        {"value":{"deviceId":"ios:example","supportedSources":["silence","file"],"source":"silence",
        "applicationId":"com.example.app","injecting":false,"pending":false,"permission":"denied",
        "history":[{"source":"file","kind":"finished","timestamp":9.25,"duration":0.5,"fileName":"test.wav"}]}}
        """.utf8)
        let topic = TrailObservationTopic<MicrophoneState>.microphone(deviceID: "ios:example")
        let state = try topic.decode(message, .value)
        #expect(state == MicrophoneState(
            deviceID: "ios:example",
            supportedSources: ["silence", "file"],
            source: "silence",
            applicationID: "com.example.app",
            injecting: false,
            pending: false,
            permission: "denied",
            history: [.init(source: "file", kind: "finished", timestamp: 9.25, duration: 0.5, fileName: "test.wav")]
        ))
    }
}

private actor MicrophoneAPIStub: APIProtocol {
    private struct UnexpectedCall: Error {}

    private let driverStatus: Components.Schemas.MicrophoneDriverState.StatusPayload
    private(set) var driverRead: Operations.GetMicrophoneDriver.Input?
    private(set) var driverActions: [Components.Schemas.MicrophoneDriverChangeRequest.ActionPayload] = []
    private(set) var driverRestarts: [Bool?] = []
    private(set) var driverConfirmations: [[String]?] = []

    init(driverStatus: Components.Schemas.MicrophoneDriverState.StatusPayload = .missing) {
        self.driverStatus = driverStatus
    }

    func getMicrophoneDriver(
        _ input: Operations.GetMicrophoneDriver.Input
    ) async throws -> Operations.GetMicrophoneDriver.Output {
        driverRead = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(status: driverStatus, openSimulators: [], simulatorsWithoutSound: []))
        ))
    }

    func changeMicrophoneDriver(
        _ input: Operations.ChangeMicrophoneDriver.Input
    ) async throws -> Operations.ChangeMicrophoneDriver.Output {
        switch input.body {
        case let .json(body):
            driverActions.append(body.action)
            driverRestarts.append(body.restartSimulators)
            driverConfirmations.append(body.confirmedSimulatorIds)
        }
        let simulator = Components.Schemas.MicrophoneDriverSimulator(deviceId: "ios-simulator:A", name: "iPhone A")
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(status: driverStatus, openSimulators: [simulator], simulatorsWithoutSound: [simulator]))
        ))
    }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        throw UnexpectedCall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        throw UnexpectedCall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        throw UnexpectedCall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        throw UnexpectedCall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        throw UnexpectedCall()
    }

    func captureScreenImage(_ input: Operations.CaptureScreenImage.Input) async throws -> Operations.CaptureScreenImage.Output {
        throw UnexpectedCall()
    }

    func capturePerceptionSnapshot(_ input: Operations.CapturePerceptionSnapshot.Input) async throws -> Operations.CapturePerceptionSnapshot.Output {
        throw UnexpectedCall()
    }

    func performInputAction(_ input: Operations.PerformInputAction.Input) async throws -> Operations.PerformInputAction.Output {
        throw UnexpectedCall()
    }

    func waitForSynchronization(_ input: Operations.WaitForSynchronization.Input) async throws -> Operations.WaitForSynchronization.Output {
        throw UnexpectedCall()
    }

    func shutdownDaemon(_ input: Operations.ShutdownDaemon.Input) async throws -> Operations.ShutdownDaemon.Output {
        throw UnexpectedCall()
    }

    private(set) var selection: Operations.SetMicrophone.Input?
    private(set) var saved: Components.Schemas.MicrophonePreset?

    func saveMicrophonePreset(
        _ input: Operations.SaveMicrophonePreset.Input
    ) async throws -> Operations.SaveMicrophonePreset.Output {
        let preset: Components.Schemas.MicrophonePreset = switch input.body {
        case let .json(body): body
        }
        saved = preset
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                applicationId: preset.selection.applicationId,
                presets: [.init(id: "preset-1", name: preset.name, selection: preset.selection)]
            ))
        ))
    }

    func getMicrophone(_ input: Operations.GetMicrophone.Input) async throws -> Operations.GetMicrophone.Output {
        .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: "android-device:TESTSERIAL01",
                supportedSources: [],
                unsupportedReason: "physicalDevice",
                source: "unsupported",
                injecting: false,
                pending: false,
                permission: "unavailable",
                history: []
            ))
        ))
    }

    func setMicrophone(_ input: Operations.SetMicrophone.Input) async throws -> Operations.SetMicrophone.Output {
        selection = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: "ios:example",
                supportedSources: ["silence", "speech"],
                source: "speech",
                applicationId: "com.example.app",
                injecting: true,
                pending: false,
                permission: "denied",
                history: [.init(source: "speech", kind: "started", timestamp: 10.25, text: "Olá")],
                level: 0.25
            ))
        ))
    }
}
