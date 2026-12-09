import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Runtime parity hardening")
struct AndroidRuntimeParityHardeningTests {
    @Test(
        "Closed R1-R3 parity slices remain Session-scoped on Android",
        arguments: AndroidClosedParitySlice.allCases
    )
    func closedParityMatrix(slice: AndroidClosedParitySlice) async throws {
        let fixture = try AndroidHardeningFixture()

        switch slice {
        case .session:
            let result = try await RuntimeConformanceHarness.exerciseSharedLifecycle(
                runtime: fixture.runtime,
                deviceID: fixture.device.deviceID
            )
            #expect(result.firstSessionID == result.secondSessionID)
            #expect(result.generation == 1)
            let idle = try #require(result.finalSnapshots.first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
            #expect(idle.claims.isEmpty)

        case .output:
            let result = try await RuntimeConformanceHarness.exerciseOutputSlice(
                runtime: fixture.runtime,
                deviceID: fixture.device.deviceID,
                applicationID: AndroidHardeningFixture.applicationID
            )
            #expect(result.screen.geometry == fixture.geometry)
            #expect(result.screenshot.geometry == fixture.geometry)
            #expect(result.perception.applicationID == AndroidHardeningFixture.applicationID)
            #expect(result.perception.elements.map(\.elementID) == ["node-0", "node-1"])
            let idle = try #require(result.finalSnapshots.first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)

        case .input:
            let requests = try AndroidHardeningFixture.inputRequests()
            let result = try await RuntimeConformanceHarness.exerciseInputSlice(
                runtime: fixture.runtime,
                deviceID: fixture.device.deviceID,
                requests: requests
            )
            #expect(result.receipts.map(\.sequence) == [1, 2])
            #expect(result.receipts.map(\.kind) == [.tap, .back])
            #expect(result.receipts.allSatisfy { $0.deviceID == fixture.device.deviceID })
            #expect(Set(result.receipts.map(\.generation)) == [1])
            let idle = try #require(result.finalSnapshots.first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
        }

        #expect(await fixture.adapter.createCount() == 1)
        await assertDrained(fixture)
    }

    @Test("Invalidation fences stale Android access and advances exactly one generation")
    func invalidationFencesGeneration() async throws {
        let fixture = try AndroidHardeningFixture()
        let first = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try AndroidHardeningFixture.owner("generation-one")
        )
        try await closingOnExit({ await first.close() }) {
            #expect(first.access.generation == 1)

            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(
                    code: .deviceChanged,
                    message: "The Android hardening fixture advanced its boot identity."
                )
            )

            do {
                _ = try await first.access.ping()
                Issue.record("Access from the retired Android generation was accepted.")
            } catch let error as TrailError {
                #expect(error.code == .sessionStale)
            } catch {
                Issue.record("Expected TrailError, received \(String(reflecting: type(of: error))).")
            }

            let replacement = try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try AndroidHardeningFixture.owner("generation-two")
            )
            try await closingOnExit({ await replacement.close() }) {
                #expect(replacement.access.generation == 2)
                #expect(replacement.access.sessionID != first.access.sessionID)
            }
        }
        await assertDrained(fixture)
    }

    private func assertDrained(_ fixture: AndroidHardeningFixture) async {
        let shutdown = await fixture.runtime.shutdown()
        let ledger = await fixture.adapter.resourceLedger()

        #expect(shutdown.cleanupFailures.isEmpty)
        #expect(await fixture.runtime.sessionSnapshots().isEmpty)
        #expect(await fixture.adapter.activeSessionCount() == 0)
        #expect(await fixture.adapter.activeSetupResourceCount() == 0)
        #expect(ledger.isEmpty)
    }
}

enum AndroidClosedParitySlice: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case session = "Device and Session"
    case output = "Output and Perception"
    case input = "Input"

    var testDescription: String { rawValue }
}

struct AndroidHardeningFixture: Sendable {
    static let applicationID = "app.vivaz.trail.sample.android"

    let device: DeviceDescriptor
    let geometry: ScreenGeometry
    let adapter: FakeSessionAdapter
    let runtime: RuntimeCoordinator

    init() throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "hardening-emulator"
        )
        device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Android Hardening Emulator",
            runtime: "Android Fake",
            observedState: .started,
            bootIdentity: "android-hardening-boot",
            observedMonotonicNanoseconds: 1
        )
        geometry = try ScreenGeometry(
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
        adapter = FakeSessionAdapter(
            adapterID: "fake-android-hardening",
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
        runtime = try RuntimeCoordinator(
            daemonBootID: "android-hardening-daemon",
            adapters: [adapter],
            clock: FakeRuntimeClock(now: 100),
            idGenerator: FakeIDGenerator()
        )
    }

    static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-hardening-\(suffix)",
            operation: "hardening.android-runtime",
            correlationID: "android-hardening-\(suffix)"
        )
    }

    static func inputRequests() throws -> [InputActionRequest] {
        try [
            InputActionRequest(
                actionID: "10000000-0000-4000-8000-000000000001",
                action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5)))
            ),
            InputActionRequest(
                actionID: "10000000-0000-4000-8000-000000000002",
                action: .physical(.back(bestEffort: false))
            ),
        ]
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        bytes += [0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        bytes += bigEndianBytes(width)
        bytes += bigEndianBytes(height)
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
