import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
import TrailAPITypes

@testable import TrailDaemon

@Suite("Daemon Tool routes reach their provider")
struct DaemonAndroidToolProtocolGuardTests {
    @Test("Android Camera reaches its provider")
    func androidCameraIsAccepted() async throws {
        try await withProtocolGuardFixture(namespace: .androidEmulator) { fixture in
            let operation = GuardedToolOperation.cameraDescribe
            let outcome = try await operation.invoke(
                handler: fixture.handler,
                deviceID: fixture.device.deviceID.rawValue,
                protocolVersion: DaemonWireProtocol.currentText,
            )

            #expect(outcome == .accepted)
            #expect(await fixture.provider.invocationCount(for: operation) == 1)
        }
    }

    @Test("Android Permissions reaches its provider")
    func androidPermissionsIsAccepted() async throws {
        try await withProtocolGuardFixture(namespace: .androidEmulator) { fixture in
            let operation = GuardedToolOperation.permissionsList
            let outcome = try await operation.invoke(
                handler: fixture.handler,
                deviceID: fixture.device.deviceID.rawValue,
                protocolVersion: DaemonWireProtocol.currentText,
            )

            #expect(outcome == .accepted)
            #expect(await fixture.provider.invocationCount(for: operation) == 1)
        }
    }

    @Test("iOS Camera reaches its provider")
    func iOSCameraIsAccepted() async throws {
        try await withProtocolGuardFixture(namespace: .iOSSimulator) { fixture in
            let operation = GuardedToolOperation.cameraDescribe
            let outcome = try await operation.invoke(
                handler: fixture.handler,
                deviceID: fixture.device.deviceID.rawValue,
                protocolVersion: DaemonWireProtocol.currentText,
            )

            #expect(outcome == .accepted)
            #expect(await fixture.provider.invocationCount(for: operation) == 1)
        }
    }

    @Test("iOS Permissions reaches its provider")
    func iOSPermissionsIsAccepted() async throws {
        try await withProtocolGuardFixture(namespace: .iOSSimulator) { fixture in
            let operation = GuardedToolOperation.permissionsList
            let outcome = try await operation.invoke(
                handler: fixture.handler,
                deviceID: fixture.device.deviceID.rawValue,
                protocolVersion: DaemonWireProtocol.currentText,
            )

            #expect(outcome == .accepted)
            #expect(await fixture.provider.invocationCount(for: operation) == 1)
        }
    }
}

private enum GuardedToolOperation: String, CaseIterable, Hashable, Sendable,
    CustomTestStringConvertible
{
    case cameraDescribe = "camera.describe"
    case cameraPreview = "camera.preview"
    case permissionsList = "permissions.list"
    case permissionsSet = "permissions.set"
    case permissionsReset = "permissions.reset"

    var testDescription: String { rawValue }

    func invoke(
        handler: DaemonOpenAPIHandler,
        deviceID: String,
        protocolVersion: String,
    ) async throws -> GuardedHandlerOutcome {
        switch self {
        case .cameraDescribe:
            let output = try await handler.describeCamera(
                .init(
                    headers: .init(xTrailProtocolVersion: protocolVersion),
                    body: .json(
                        .init(
                            deviceId: deviceID,
                            clientKind: .test,
                            clientInstanceId: "daemon-android-tool-protocol-guards",
                        )),
                ))
            switch output {
            case .ok:
                return .accepted
            case let .default(statusCode, response):
                return try GuardedHandlerOutcome.rejection(
                    statusCode: statusCode,
                    response: response,
                )
            }

        case .cameraPreview:
            let output = try await handler.captureCameraPreview(
                .init(
                    headers: .init(xTrailProtocolVersion: protocolVersion),
                    body: .json(
                        .init(
                            deviceId: deviceID,
                            clientKind: .test,
                            clientInstanceId: "daemon-android-tool-protocol-guards",
                            format: .png,
                        )),
                ))
            switch output {
            case .ok, .noContent:
                return .accepted
            case let .default(statusCode, response):
                return try GuardedHandlerOutcome.rejection(
                    statusCode: statusCode,
                    response: response,
                )
            }

        case .permissionsList:
            let output = try await handler.listAppPermissions(
                .init(
                    headers: .init(xTrailProtocolVersion: protocolVersion),
                    body: .json(permissionRequest(deviceID: deviceID)),
                ))
            switch output {
            case .ok:
                return .accepted
            case let .default(statusCode, response):
                return try GuardedHandlerOutcome.rejection(
                    statusCode: statusCode,
                    response: response,
                )
            }

        case .permissionsSet:
            let output = try await handler.setAppPermission(
                .init(
                    headers: .init(xTrailProtocolVersion: protocolVersion),
                    body: .json(
                        .init(
                            deviceId: deviceID,
                            clientKind: .test,
                            clientInstanceId: "daemon-android-tool-protocol-guards",
                            bundleId: Self.bundleID,
                            kind: .camera,
                            status: .granted,
                        )),
                ))
            switch output {
            case .ok:
                return .accepted
            case let .default(statusCode, response):
                return try GuardedHandlerOutcome.rejection(
                    statusCode: statusCode,
                    response: response,
                )
            }

        case .permissionsReset:
            let output = try await handler.resetAppPermissions(
                .init(
                    headers: .init(xTrailProtocolVersion: protocolVersion),
                    body: .json(permissionRequest(deviceID: deviceID)),
                ))
            switch output {
            case .ok:
                return .accepted
            case let .default(statusCode, response):
                return try GuardedHandlerOutcome.rejection(
                    statusCode: statusCode,
                    response: response,
                )
            }
        }
    }

    private func permissionRequest(
        deviceID: String,
    ) -> Components.Schemas.AppPermissionsRequest {
        .init(
            deviceId: deviceID,
            clientKind: .test,
            clientInstanceId: "daemon-android-tool-protocol-guards",
            bundleId: Self.bundleID,
        )
    }

    static let bundleID = "com.example.ProtocolGuards"
}

private enum GuardedHandlerOutcome: Equatable, Sendable {
    case accepted
    case rejected(statusCode: Int, protocolMismatch: Bool)

    static func rejection(
        statusCode: Int,
        response: Components.Responses.ErrorResponse,
    ) throws -> GuardedHandlerOutcome {
        let envelope = try response.body.json
        return .rejected(
            statusCode: statusCode,
            protocolMismatch: envelope.error.code == .protocolMismatch,
        )
    }
}

private struct ProtocolGuardFixture: Sendable {
    let device: DeviceDescriptor
    let provider: ProtocolGuardToolProvider
    let application: DaemonApplication
    let handler: DaemonOpenAPIHandler

    static func make(namespace: DeviceNamespace) throws -> ProtocolGuardFixture {
        let device: DeviceDescriptor = switch namespace {
        case .androidEmulator, .androidDevice:
            try DeviceDescriptor(
                deviceID: DeviceID(
                    namespace: .androidEmulator,
                    nativeIdentifier: "Pixel_9_API_36",
                ),
                platform: .android,
                environment: .emulator,
                name: "Protocol Guard Pixel",
                runtime: "Android Test",
                observedState: .started,
                bootIdentity: "android-protocol-guard-boot",
                observedMonotonicNanoseconds: 1,
            )
        case .iOSSimulator, .iOSDevice:
            try DeviceDescriptor(
                deviceID: DeviceID(
                    namespace: .iOSSimulator,
                    nativeIdentifier: "ios-protocol-guard-device",
                ),
                platform: .iOS,
                environment: .simulator,
                name: "Protocol Guard iPhone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: "ios-protocol-guard-boot",
                observedMonotonicNanoseconds: 1,
            )
        }

        let adapter = FakeSessionAdapter(
            adapterID: "protocol-guard-\(namespace.rawValue)",
            namespace: namespace,
            devices: [device],
        )
        let provider = ProtocolGuardToolProvider(namespace: namespace)
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-protocol-guard-boot",
            adapters: [adapter],
            toolProviders: [provider],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        let application = DaemonApplication(runtimeService: runtimeService)
        return ProtocolGuardFixture(
            device: device,
            provider: provider,
            application: application,
            handler: DaemonOpenAPIHandler(
                application: application,
                correlationGenerator: ProtocolGuardCorrelationIDGenerator(),
            ),
        )
    }
}

private func withProtocolGuardFixture<Result: Sendable>(
    namespace: DeviceNamespace,
    _ body: (ProtocolGuardFixture) async throws -> Result,
) async throws -> Result {
    let fixture = try ProtocolGuardFixture.make(namespace: namespace)
    do {
        let result = try await body(fixture)
        _ = await (fixture.application.beginShutdown()).value
        return result
    } catch {
        _ = await (fixture.application.beginShutdown()).value
        throw error
    }
}

private struct ProtocolGuardCorrelationIDGenerator: DaemonCorrelationIDGenerating {
    func makeCorrelationID() -> String { "corr-android-tool-protocol-guard" }
}

private actor ProtocolGuardInvocationCounter {
    private var counts: [GuardedToolOperation: Int] = [:]

    func record(_ operation: GuardedToolOperation) {
        counts[operation, default: 0] += 1
    }

    func count(for operation: GuardedToolOperation) -> Int {
        counts[operation, default: 0]
    }
}

private final class ProtocolGuardToolProvider: CameraToolProvider, PermissionsToolProvider,
    Sendable
{
    let providerID: String
    let namespace: DeviceNamespace
    private let counter = ProtocolGuardInvocationCounter()

    init(namespace: DeviceNamespace) {
        providerID = "protocol-guard-tools-\(namespace.rawValue)"
        self.namespace = namespace
    }

    func invocationCount(for operation: GuardedToolOperation) async -> Int {
        await counter.count(for: operation)
    }

    func capabilities(
        for context: ToolSessionContext,
    ) async throws -> [ToolCapabilityAvailability] {
        _ = context
        return []
    }

    func describeCamera(
        for context: ToolSessionContext,
    ) async throws -> CameraCapabilityDescription {
        _ = context
        await counter.record(.cameraDescribe)
        return CameraCapabilityDescription(
            supportedSources: [.image],
            runtime: CameraRuntimeSnapshot(state: .off),
        )
    }

    func cameraPreview(
        _ request: CameraPreviewRequest,
        for context: ToolSessionContext,
    ) async throws -> CameraPreviewPayload {
        _ = request
        _ = context
        await counter.record(.cameraPreview)
        return CameraPreviewPayload(frame: nil)
    }

    func listPermissions(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload {
        _ = context
        await counter.record(.permissionsList)
        return permissionPayload(bundleID: bundleID, status: .granted)
    }

    func setPermission(
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload {
        _ = context
        await counter.record(.permissionsSet)
        return AppPermissionsProviderPayload(
            bundleID: bundleID,
            permissions: [permission(kind: kind, status: status)],
        )
    }

    func resetPermissions(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload {
        _ = context
        await counter.record(.permissionsReset)
        return permissionPayload(bundleID: bundleID, status: .notDetermined)
    }

    func setCameraSource(
        _ selection: CameraSourceSelection,
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        _ = selection
        _ = context
        throw unexpectedCameraOperation("set")
    }

    func clearCamera(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        _ = context
        throw unexpectedCameraOperation("clear")
    }

    func cameraRuntimeHealth(
        for context: ToolSessionContext,
    ) async throws -> CameraRuntimeHealthPayload {
        _ = context
        throw unexpectedCameraOperation("health")
    }

    func restartCameraRuntime(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        _ = context
        throw unexpectedCameraOperation("restart")
    }

    func releaseCameraRuntime(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        _ = context
        throw unexpectedCameraOperation("release")
    }

    func confirmCameraActive(
        for context: ToolSessionContext,
    ) async throws -> CameraActivationConfirmationPayload {
        _ = context
        throw unexpectedCameraOperation("confirm")
    }

    func readCameraCodes(
        for context: ToolSessionContext,
    ) async throws -> CameraCodesPayload {
        _ = context
        throw unexpectedCameraOperation("codes")
    }

    private func permissionPayload(
        bundleID: String,
        status: PermissionStatus,
    ) -> AppPermissionsProviderPayload {
        AppPermissionsProviderPayload(
            bundleID: bundleID,
            permissions: [permission(kind: .camera, status: status)],
        )
    }

    private func permission(
        kind: PermissionKind,
        status: PermissionStatus,
    ) -> AppPermission {
        AppPermission(
            kind: kind,
            status: status,
            settableStatuses: [.notDetermined, .denied, .granted],
            nativeIdentifiers: ["protocol-guard.permission.\(kind.rawValue)"],
        )
    }

    private func unexpectedCameraOperation(_ operation: String) -> TrailError {
        TrailError(
            code: .internal,
            message: "Unexpected Camera operation in protocol guard test.",
            details: [.init(key: "operation", value: operation)],
        )
    }
}
