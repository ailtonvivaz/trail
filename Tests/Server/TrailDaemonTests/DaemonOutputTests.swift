import Foundation
import OpenAPIRuntime
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon Output slice")
struct DaemonOutputTests {
    @Test("Application Output operations are finite and share the Runtime Session")
    func applicationOutputIsFinite() async throws {
        let fixture = try Fixture.make()

        let screen = try await fixture.application.getScreenInfo(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("screen", operation: "screen.info")
        )
        let screenshot = try await fixture.application.captureScreenshot(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("screenshot", operation: "screenshot.capture")
        )
        let perception = try await fixture.application.capturePerceptionSnapshot(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("perception", operation: "perception.snapshot"),
            request: try PerceptionRequest(applicationID: Self.applicationID)
        )

        #expect(screen.sessionID == screenshot.sessionID)
        #expect(screen.sessionID == perception.sessionID)
        #expect(screen.generation == screenshot.generation)
        #expect(screen.generation == perception.generation)
        #expect(screenshot.png == Self.png)
        #expect(perception.elements.map(\.elementID) == ["node-0", "node-1"])

        let idle = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        #expect(idle.claims.isEmpty)

        let events = await fixture.adapter.recordedEvents()
        #expect(events.filter { $0.stage == .screen }.count == 1)
        #expect(events.filter { $0.stage == .screenshot }.count == 1)
        #expect(events.filter { $0.stage == .perception }.count == 1)

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("REST Output maps canonical JSON and an unencoded PNG with complete metadata headers")
    func restOutputMapping() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-output")
        )
        let outputRequest = Components.Schemas.OutputRequest(
            deviceId: fixture.device.deviceID.rawValue,
            clientKind: .test,
            clientInstanceId: "daemon-output-tests"
        )

        let screenOutput = try await handler.getScreenInfo(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(outputRequest)
        ))
        let screenResponse = try #require(Self.okScreen(screenOutput))
        let screen = try screenResponse.body.json
        #expect(screenResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(screen.geometry.viewportInScreenPoints == .init(
            x: 10,
            y: 20,
            width: 100,
            height: 200
        ))
        #expect(screen.geometry.pixelSize == .init(width: 200, height: 400))
        #expect(screen.geometry.orientation == .portrait)
        #expect(screen.geometry.devicePhysicalOrientation == .portrait)
        #expect(screen.metadata.correlationId == "corr-output")

        let screenshotOutput = try await handler.captureScreenImage(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(outputRequest)
        ))
        let screenshotResponse = try #require(Self.okScreenshot(screenshotOutput))
        let headers = screenshotResponse.headers
        #expect(headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(headers.xTrailCorrelationID == "corr-output")
        #expect(headers.xTrailSessionID == screen.sessionId)
        #expect(headers.xTrailSessionGeneration == screen.generation)
        #expect(headers.xTrailCapturedAtNanoseconds != nil)
        #expect(headers.xTrailViewportX == 10)
        #expect(headers.xTrailViewportY == 20)
        #expect(headers.xTrailViewportWidth == 100)
        #expect(headers.xTrailViewportHeight == 200)
        #expect(headers.xTrailPixelWidth == 200)
        #expect(headers.xTrailPixelHeight == 400)
        #expect(headers.xTrailScreenScale == 2)
        #expect(headers.xTrailScreenOrientation == .portrait)
        #expect(headers.xTrailDevicePhysicalOrientation == .portrait)
        #expect(headers.xTrailContentSHA256 == String(repeating: "a", count: 64))
        let receivedPNG = try await Data(
            collecting: screenshotResponse.body.png,
            upTo: ScreenOutputLimits.maximumScreenshotBytes
        )
        #expect(receivedPNG == Self.png)

        let perceptionOutput = try await handler.capturePerceptionSnapshot(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "daemon-output-tests",
                applicationId: Self.applicationID
            ))
        ))
        let perceptionResponse = try #require(Self.okPerception(perceptionOutput))
        let perception = try perceptionResponse.body.json
        #expect(perceptionResponse.headers.xTrailProtocolVersion == DaemonWireProtocol.currentText)
        #expect(perception.applicationId == Self.applicationID)
        #expect(perception.sessionId == screen.sessionId)
        #expect(perception.generation == screen.generation)
        #expect(perception.quality == .complete)
        #expect(!perception.truncated)
        #expect(perception.elements.map(\.elementId) == ["node-0", "node-1"])
        #expect(perception.elements[1].parentElementId == "node-0")
        #expect(perception.elements[1].role == .button)
        #expect(perception.metadata.correlationId == "corr-output")

        let idle = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A background application is a 409 semantic failure and preserves the Session")
    func applicationNotForegroundIsConflict() async throws {
        let fixture = try Fixture.make()
        let handler = DaemonOpenAPIHandler(
            application: fixture.application,
            correlationGenerator: FixedCorrelationIDGenerator(value: "corr-background")
        )

        let output = try await handler.capturePerceptionSnapshot(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "background-app",
                applicationId: "app.vivaz.background"
            ))
        ))
        let failure = try #require(Self.defaultPerception(output))
        #expect(failure.statusCode == 409)
        #expect(try failure.response.body.json.error.code == .applicationNotForeground)

        let idle = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(idle.state == .ready)
        #expect(idle.refcount == 0)
        #expect(idle.owners.isEmpty)
        #expect(idle.lastFailure == nil)

        _ = await (await fixture.application.beginShutdown()).value
    }

    private static let applicationID = "app.vivaz.sample"
    private static let png = pngHeader(width: 200, height: 400)

    private static func owner(
        _ suffix: String,
        operation: String
    ) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "daemon-output-\(suffix)",
            operation: operation,
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func okScreen(
        _ output: Operations.GetScreenInfo.Output
    ) -> Operations.GetScreenInfo.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func okScreenshot(
        _ output: Operations.CaptureScreenImage.Output
    ) -> Operations.CaptureScreenImage.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func okPerception(
        _ output: Operations.CapturePerceptionSnapshot.Output
    ) -> Operations.CapturePerceptionSnapshot.Output.Ok? {
        if case let .ok(response) = output { return response }
        return nil
    }

    private static func defaultPerception(
        _ output: Operations.CapturePerceptionSnapshot.Output
    ) -> (statusCode: Int, response: Components.Responses.ErrorResponse)? {
        if case let .default(statusCode, response) = output { return (statusCode, response) }
        return nil
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var pngBytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        pngBytes += [0, 0, 0, 13]
        pngBytes += Array("IHDR".utf8)
        pngBytes += bytes(of: width)
        pngBytes += bytes(of: height)
        return Data(pngBytes)
    }

    private static func bytes(of value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }

    private struct FixedCorrelationIDGenerator: DaemonCorrelationIDGenerating {
        let value: String

        func makeCorrelationID() -> String { value }
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let application: DaemonApplication

        static func make() throws -> Fixture {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(
                    namespace: .iOSSimulator,
                    nativeIdentifier: "daemon-output-device"
                ),
                platform: .iOS,
                environment: .simulator,
                name: "Output iPhone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: "daemon-output-boot",
                observedMonotonicNanoseconds: 100
            )
            let geometry = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(
                    x: 10,
                    y: 20,
                    width: 100,
                    height: 200
                ),
                pixelSize: ScreenPixelSize(width: 200, height: 400),
                scale: 2,
                devicePhysicalOrientation: .portrait
            )
            let screenshot = try PlatformScreenshot(
                png: DaemonOutputTests.png,
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            )
            let perception = PlatformPerceptionObservation(
                applicationID: DaemonOutputTests.applicationID,
                geometry: geometry,
                nodes: [
                    PlatformPerceptionNode(
                        index: 0,
                        parentIndex: nil,
                        role: .application,
                        platformRole: "Application",
                        frameInScreenPoints: geometry.viewportInScreenPoints,
                        enabled: true
                    ),
                    PlatformPerceptionNode(
                        index: 1,
                        parentIndex: 0,
                        role: .button,
                        platformRole: "Button",
                        accessibilityIdentifier: "continue",
                        label: "Continue",
                        frameInScreenPoints: try ScreenRect(
                            x: 20,
                            y: 40,
                            width: 80,
                            height: 44
                        ),
                        enabled: true,
                        focused: false,
                        selected: false
                    ),
                ]
            )
            let adapter = FakeSessionAdapter(
                devices: [device],
                outputFixture: FakeOutputFixture(
                    screen: geometry,
                    screenshot: screenshot,
                    perceptionByApplicationID: [
                        DaemonOutputTests.applicationID: perception
                    ]
                )
            )
            let runtimeService = try DaemonRuntimeService(
                daemonBootID: "daemon-output-tests",
                adapters: [adapter],
                clock: FakeRuntimeClock(now: 1_000),
                idGenerator: FakeIDGenerator()
            )
            return Fixture(
                device: device,
                adapter: adapter,
                application: DaemonApplication(runtimeService: runtimeService)
            )
        }
    }
}
