import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Android Runtime portability")
struct RuntimeAndroidPortabilityTests {
    private static let applicationID = "app.vivaz.trail.sample.android"

    @Test("Android exercises the shared R1-R3 capabilities without a platform branch")
    func sharedCapabilities() async throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "emulator-5554"
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Pixel",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "android-boot-conformance",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 50, height: 100),
            pixelSize: ScreenPixelSize(width: 100, height: 200),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
        let screenshot = try PlatformScreenshot(
            png: Self.pngHeader(width: 100, height: 200),
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        let perception = PlatformPerceptionObservation(
            applicationID: Self.applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "android.view.View",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1,
                    parentIndex: 0,
                    role: .button,
                    platformRole: "android.widget.Button",
                    accessibilityIdentifier: "continue",
                    label: "Continue",
                    frameInScreenPoints: try ScreenRect(x: 5, y: 10, width: 40, height: 20),
                    enabled: true
                ),
            ]
        )
        let adapter = FakeSessionAdapter(
            adapterID: "fake-android-emulator",
            namespace: .androidEmulator,
            devices: [device],
            outputFixture: FakeOutputFixture(
                screen: geometry,
                screenshot: screenshot,
                perceptionByApplicationID: [Self.applicationID: perception]
            ),
            inputFixture: FakeInputFixture(
                result: PlatformActionResult(
                    resolution: nil,
                    resolutionNanoseconds: 10,
                    dispatchNanoseconds: 20
                )
            )
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-android-conformance",
            adapters: [adapter],
            clock: FakeRuntimeClock(now: 100),
            idGenerator: FakeIDGenerator()
        )

        let lifecycle = try await RuntimeConformanceHarness.exerciseSharedLifecycle(
            runtime: runtime,
            deviceID: deviceID
        )
        #expect(lifecycle.firstSessionID == lifecycle.secondSessionID)
        #expect(lifecycle.generation == 1)
        #expect(lifecycle.finalSnapshots.first?.owners.isEmpty == true)

        let output = try await RuntimeConformanceHarness.exerciseOutputSlice(
            runtime: runtime,
            deviceID: deviceID,
            applicationID: Self.applicationID
        )
        #expect(output.screen.sessionID == lifecycle.firstSessionID)
        #expect(output.screenshot.geometry == geometry)
        #expect(output.perception.deviceID == deviceID)
        #expect(output.perception.applicationID == Self.applicationID)
        #expect(output.perception.elements.map(\.elementID) == ["node-0", "node-1"])

        let requests = try [
            InputActionRequest(
                actionID: "00000000-0000-4000-8000-000000000001",
                action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5)))
            ),
            InputActionRequest(
                actionID: "00000000-0000-4000-8000-000000000002",
                action: .physical(.back(bestEffort: false))
            ),
        ]
        let input = try await RuntimeConformanceHarness.exerciseInputSlice(
            runtime: runtime,
            deviceID: deviceID,
            requests: requests
        )
        #expect(input.receipts.map(\.deviceID) == [deviceID, deviceID])
        #expect(input.receipts.map(\.sequence) == [1, 2])
        #expect(input.receipts.map(\.kind) == [.tap, .back])
        #expect(input.receipts.allSatisfy { $0.sessionID == lifecycle.firstSessionID })
        #expect(input.finalSnapshots.first?.owners.isEmpty == true)
        #expect(await adapter.createCount() == 1)

        let shutdown = await runtime.shutdown()
        #expect(shutdown.cleanupFailures.isEmpty)
        #expect(await adapter.resourceLedger().isEmpty)
        #expect(await runtime.sessionSnapshots().isEmpty)
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        bytes += [0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        bytes += Self.bigEndianBytes(width)
        bytes += Self.bigEndianBytes(height)
        return Data(bytes)
    }

    private static func bigEndianBytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }
}
