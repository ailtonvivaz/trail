import Foundation
import TrailRuntime
import TrailRuntimeTestSupport
import TrailAPITypes
@testable import TrailDaemon

/// Produces the exact JSON body the daemon serves for `capturePerceptionSnapshot`, built by the
/// real Runtime projection and `DaemonWireMapper` over a fake platform tree.
///
/// This file imports only the daemon side so its generated `Components` never meet the client's.
enum DaemonPerceptionWire {
    static let applicationID = "app.vivaz.wire"
    static let correlationID = "corr-wire-contract"

    enum Projection {
        case omitted
        case canonical
        case agent
    }

    static let longLabel = String(repeating: "Termos e condições ", count: 6)

    /// `withClippingAndOffscreen` adds a button whose label the agent projection cuts and a text
    /// below the viewport, which the agent projection turns into an `offscreen` hint.
    static func responseJSON(
        projection: Projection,
        protocolVersion: String = DaemonWireProtocol.currentText,
        withClippingAndOffscreen: Bool = false
    ) async throws -> Data {
        let fixture = try makeApplication(withClippingAndOffscreen: withClippingAndOffscreen)
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: correlationID)
        )
        let wireProjection: Components.Schemas.PerceptionProjection? = switch projection {
        case .omitted: nil
        case .canonical: .canonical
        case .agent: .agent
        }
        let output = try await handler.capturePerceptionSnapshot(.init(
            headers: .init(xTrailProtocolVersion: protocolVersion),
            body: .json(.init(
                deviceId: fixture.deviceID,
                clientKind: .test,
                clientInstanceId: "wire-contract",
                applicationId: applicationID,
                projection: wireProjection
            ))
        ))
        _ = await (await fixture.application.beginShutdown()).value
        guard case let .ok(response) = output, case let .json(body) = response.body else {
            throw WireContractFixtureError.unexpectedResponse("\(output)")
        }
        return try JSONEncoder().encode(body)
    }

    /// application → unlabeled container → (button, container → nested button, label).
    ///
    /// The scaffolding the agent projection removes makes its surviving elements non-contiguous
    /// in the canonical tree, so the agent list cannot be a re-parented tree.
    private static func makeApplication(
        withClippingAndOffscreen: Bool
    ) throws -> (application: DaemonApplication, deviceID: String) {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "wire-contract-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Wire iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "wire-contract-boot",
            observedMonotonicNanoseconds: 100
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 400, height: 800),
            pixelSize: ScreenPixelSize(width: 1_200, height: 2_400),
            scale: 3,
            devicePhysicalOrientation: .portrait
        )
        let screenshot = try PlatformScreenshot(
            png: pngHeader(width: 1_200, height: 2_400),
            geometry: geometry,
            sha256: String(repeating: "b", count: 64)
        )
        func rect(_ y: Double) throws -> ScreenRect {
            try ScreenRect(x: 20, y: y, width: 200, height: 44)
        }
        let extra: [PlatformPerceptionNode] = withClippingAndOffscreen ? [
            PlatformPerceptionNode(
                index: 6, parentIndex: 1, role: .button, platformRole: "Button",
                label: longLabel, frameInScreenPoints: try rect(400), enabled: true
            ),
            PlatformPerceptionNode(
                index: 7, parentIndex: 1, role: .text, platformRole: "StaticText",
                label: "Footer", frameInScreenPoints: try rect(1_000), enabled: true
            ),
            // The system keyboard (B7): never an element, only `keyboardVisible`.
            PlatformPerceptionNode(
                index: 8, parentIndex: 1, role: .keyboard, platformRole: "Keyboard",
                frameInScreenPoints: try rect(600), enabled: true
            ),
            PlatformPerceptionNode(
                index: 9, parentIndex: 8, role: .key, platformRole: "Key",
                label: "q", frameInScreenPoints: try rect(600), enabled: true
            ),
        ] : []
        let perception = PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: try baseNodes(geometry: geometry, rect: rect) + extra
        )
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: FakeOutputFixture(
                screen: geometry,
                screenshot: screenshot,
                perceptionByApplicationID: [applicationID: perception]
            )
        )
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "wire-contract",
            adapters: [adapter],
            clock: FakeRuntimeClock(now: 1_000),
            idGenerator: FakeIDGenerator()
        )
        return (DaemonApplication(runtimeService: runtimeService), device.deviceID.rawValue)
    }

    private static func baseNodes(
        geometry: ScreenGeometry,
        rect: (Double) throws -> ScreenRect
    ) throws -> [PlatformPerceptionNode] {
        [
                PlatformPerceptionNode(
                    index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints, enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1, parentIndex: 0, role: .other, platformRole: "Other",
                    frameInScreenPoints: geometry.viewportInScreenPoints, enabled: true
                ),
                PlatformPerceptionNode(
                    index: 2, parentIndex: 1, role: .button, platformRole: "Button",
                    accessibilityIdentifier: "continue", label: "Continue",
                    frameInScreenPoints: try rect(100), enabled: true
                ),
                PlatformPerceptionNode(
                    index: 3, parentIndex: 1, role: .other, platformRole: "Other",
                    frameInScreenPoints: try rect(200), enabled: true
                ),
                PlatformPerceptionNode(
                    index: 4, parentIndex: 3, role: .button, platformRole: "Button",
                    label: "Cancel", frameInScreenPoints: try rect(220), enabled: true
                ),
                PlatformPerceptionNode(
                    index: 5, parentIndex: 1, role: .text, platformRole: "StaticText",
                    label: "Welcome", frameInScreenPoints: try rect(300), enabled: true
                ),
        ]
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        for value in [width, height] {
            bytes += [24, 16, 8, 0].map { UInt8((value >> $0) & 0xff) }
        }
        return Data(bytes)
    }
}

enum WireContractFixtureError: Error {
    case unexpectedResponse(String)
}

private struct FixedCorrelationIDGenerator: DaemonCorrelationIDGenerating {
    let value: String

    func makeCorrelationID() -> String { value }
}
