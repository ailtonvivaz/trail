import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("Local app instance wire")
struct TrailClientAppInstanceTests {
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
    func openAppInstance(build: String) async throws -> AppInstanceReceipt { throw UnexpectedAppInstanceCall() }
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
            state: .ready, operations: ["snapshot", "tap"]
        )
    }

    private(set) var build: String?
    private(set) var discarded: String?

    func snapshot() -> Components.Schemas.AppInstancesResponse {
        .init(instances: discarded == nil ? [Self.instance] : [], metadata: Self.metadata)
    }

    func listInstances(_ input: Operations.ListInstances.Input) async throws -> Operations.ListInstances.Output {
        .ok(.init(headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description), body: .json(snapshot())))
    }

    func openInstance(_ input: Operations.OpenInstance.Input) async throws -> Operations.OpenInstance.Output {
        switch input.body {
        case let .json(body): build = body.build
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(instance: Self.instance, metadata: Self.metadata))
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
