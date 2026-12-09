import Foundation
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator host Camera catalog")
struct IOSSimulatorHostCameraCatalogTests {
    @Test("Provider maps stable IDs, kinds, default state and keeps virtual devices")
    func mapsHostCameraCatalogWithoutFiltering() async throws {
        let fixture = try await IOSHostCameraSessionFixture.make()
        let provider = IOSSimulatorToolsProvider()
        let source = IOSHostCameraCatalogStub(
            value: IOSHostCameraCatalogSnapshot(
                authorization: .authorized,
                devices: [
                    CameraHostDevice(id: "builtin-id", name: "Built-in Camera", kind: .builtIn),
                    CameraHostDevice(id: "desk-id", name: "Desk View", kind: .deskView),
                    CameraHostDevice(id: "virtual-id", name: "Virtual Camera", kind: .virtual),
                ],
                defaultDeviceID: "builtin-id"
            )
        )

        do {
            let catalog = try await provider.listHostCameras(
                for: fixture.context,
                catalog: source
            )

            #expect(catalog.authorization == .authorized)
            #expect(catalog.devices.map(\.id) == ["builtin-id", "desk-id", "virtual-id"])
            #expect(catalog.devices.map(\.kind) == [.builtIn, .deskView, .virtual])
            #expect(catalog.devices.allSatisfy { $0.supported })
            #expect(catalog.devices.map(\.selected) == [false, false, false])
            #expect(catalog.devices.map(\.isDefault) == [true, false, false])
            #expect(catalog.devices.allSatisfy { $0.diagnostics.isEmpty })
            #expect(catalog.diagnostics.isEmpty)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    @Test(
        "Provider exposes host TCC even when no device can be enumerated",
        arguments: IOSHostAuthorizationCase.allCases
    )
    fileprivate func mapsHostAuthorization(
        _ authorizationCase: IOSHostAuthorizationCase
    ) async throws {
        let fixture = try await IOSHostCameraSessionFixture.make()
        let provider = IOSSimulatorToolsProvider()
        let source = IOSHostCameraCatalogStub(
            value: IOSHostCameraCatalogSnapshot(
                authorization: authorizationCase.providerValue,
                devices: [],
                defaultDeviceID: nil
            )
        )

        do {
            let catalog = try await provider.listHostCameras(
                for: fixture.context,
                catalog: source
            )

            #expect(catalog.authorization == authorizationCase.expectedValue)
            #expect(catalog.devices.isEmpty)
            #expect(catalog.diagnostics.map(\.code) == [authorizationCase.diagnosticCode])
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    @Test("Provider preserves host catalog failures")
    func preservesCatalogFailure() async throws {
        let fixture = try await IOSHostCameraSessionFixture.make()
        let provider = IOSSimulatorToolsProvider()
        let expected = TrailError(
            code: .hostTransportUnavailable,
            message: "Host Camera discovery failed.",
            details: [.init(key: "operation", value: "host-cameras")]
        )

        do {
            _ = try await provider.listHostCameras(
                for: fixture.context,
                catalog: IOSHostCameraCatalogFailure(error: expected)
            )
            Issue.record("Expected host Camera discovery failure")
        } catch let error as TrailError {
            #expect(error.code == expected.code)
            #expect(error.message == expected.message)
            #expect(error.details == expected.details)
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }
        await fixture.close()
    }

    @Test("Provider propagates cancellation while host discovery is suspended")
    func propagatesCatalogCancellation() async throws {
        let fixture = try await IOSHostCameraSessionFixture.make()
        let provider = IOSSimulatorToolsProvider()
        let gate = IOSHostCameraCatalogGate()
        let task = Task {
            try await provider.listHostCameras(
                for: fixture.context,
                catalog: IOSHostCameraSuspendingCatalog(gate: gate)
            )
        }

        await gate.waitUntilEntered()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected host Camera discovery cancellation")
        } catch is CancellationError {
            // Cancellation remains cancellation rather than a provider failure.
        } catch {
            Issue.record("Expected CancellationError, received \(error)")
        }

        await fixture.close()
    }
}

private enum IOSHostAuthorizationCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case denied
    case restricted
    case notDetermined

    var testDescription: String { rawValue }

    var providerValue: CameraHostAuthorization {
        switch self {
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        }
    }

    var expectedValue: HostCameraAuthorizationState {
        switch self {
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        }
    }

    var diagnosticCode: String {
        switch self {
        case .denied: "ios_camera_host_authorization_denied"
        case .restricted: "ios_camera_host_authorization_restricted"
        case .notDetermined: "ios_camera_host_authorization_not_determined"
        }
    }
}

private struct IOSHostCameraCatalogStub: IOSHostCameraCatalogListing {
    let value: IOSHostCameraCatalogSnapshot

    func snapshot() async throws -> IOSHostCameraCatalogSnapshot { value }
}

private struct IOSHostCameraCatalogFailure: IOSHostCameraCatalogListing {
    let error: TrailError

    func snapshot() async throws -> IOSHostCameraCatalogSnapshot { throw error }
}

private struct IOSHostCameraSuspendingCatalog: IOSHostCameraCatalogListing {
    let gate: IOSHostCameraCatalogGate

    func snapshot() async throws -> IOSHostCameraCatalogSnapshot {
        await gate.enter()
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return IOSHostCameraCatalogSnapshot(
            authorization: .authorized,
            devices: [],
            defaultDeviceID: nil
        )
    }
}

private actor IOSHostCameraCatalogGate {
    private var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() {
        entered = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private struct IOSHostCameraSessionFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    static func make() async throws -> Self {
        let nativeIdentifier = "HOST-CAMERA-\(UUID().uuidString)"
        let deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: nativeIdentifier
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Host Camera Test Simulator",
            runtime: "test-runtime",
            observedState: .started,
            bootIdentity: "boot-\(nativeIdentifier)",
            observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-\(nativeIdentifier)",
            adapters: [
                FakeSessionAdapter(namespace: .iOSSimulator, devices: [device]),
            ]
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "host-camera-tests",
            operation: "tools.camera.host-cameras",
            correlationID: nativeIdentifier
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        return Self(runtime: runtime, handle: handle)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}
