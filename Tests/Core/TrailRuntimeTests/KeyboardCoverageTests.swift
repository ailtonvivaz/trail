import Foundation
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Keyboard over an action's target", .timeLimit(.minutes(1)))
struct KeyboardCoverageTests {
    private static let applicationID = "com.example.app"

    @Test("A covered Android target sends neither Back nor the tap")
    func coveredTarget() async throws {
        let (runtime, adapter, deviceID) = try Self.session()
        let request = try InputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000001",
            action: .element(.tap(
                application: .identifier(Self.applicationID),
                query: ElementQuery(label: "Search")
            ))
        )

        do {
            _ = try await runtime.withSession(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: .test,
                    clientInstanceID: "keyboard",
                    operation: "input.tap",
                    correlationID: "keyboard"
                )
            ) { try await $0.performInput(request) }
            Issue.record("The keyboard covers the tap target.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
            #expect(error.details.contains(.init(key: "cause", value: "keyboard")))
        }

        let inputs = await adapter.recordedEvents().filter { $0.stage == .input }.map(\.detail)
        #expect(inputs.isEmpty)
        _ = await runtime.shutdown()
    }

    /// The Android Runner's shape: the app's window, then the keyboard's as one leaf.
    private static func observation(
        buttonY: Double,
        keyboard: Bool
    ) throws -> PlatformPerceptionObservation {
        let screen = try ScreenRect(x: 0, y: 0, width: 400, height: 800)
        var nodes = [
            PlatformPerceptionNode(
                index: 0, parentIndex: nil, role: .application, platformRole: "android.app.Application",
                frameInScreenPoints: screen, enabled: true
            ),
            PlatformPerceptionNode(
                index: 1, parentIndex: 0, role: .window, platformRole: "android.view.Window",
                frameInScreenPoints: screen, enabled: true
            ),
            PlatformPerceptionNode(
                index: 2, parentIndex: 1, role: .button, platformRole: "android.widget.Button",
                label: "Search", frameInScreenPoints: try ScreenRect(x: 20, y: buttonY, width: 360, height: 48),
                enabled: true
            ),
        ]
        if keyboard {
            nodes.append(PlatformPerceptionNode(
                index: nodes.count, parentIndex: 0, role: .keyboard, platformRole: "android.view.Window",
                frameInScreenPoints: try ScreenRect(x: 0, y: 500, width: 400, height: 300), enabled: true
            ))
        }
        return PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: try ScreenGeometry(
                viewportInScreenPoints: screen,
                pixelSize: ScreenPixelSize(width: 800, height: 1_600),
                scale: 2
            ),
            nodes: nodes,
            keyboardVisible: keyboard
        )
    }

    private static func session() throws -> (RuntimeCoordinator, FakeSessionAdapter, DeviceID) {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "keyboard-device"),
            platform: .android,
            environment: .emulator,
            name: "Keyboard Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-keyboard",
            observedMonotonicNanoseconds: 1
        )
        let screen = try observation(buttonY: 600, keyboard: true)
        var input = FakeInputFixture(result: PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 10,
            dispatchNanoseconds: 20
        ))
        input.elementGrounding = .runtime
        let adapter = FakeSessionAdapter(
            namespace: device.deviceID.namespace,
            devices: [device],
            outputFixture: FakeOutputFixture(
                screen: screen.geometry,
                screenshot: try PlatformScreenshot(
                    png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]
                        + Array("IHDR".utf8) + [0, 0, 3, 32, 0, 0, 6, 64]),
                    geometry: screen.geometry,
                    sha256: String(repeating: "a", count: 64)
                ),
                perceptionByApplicationID: [applicationID: screen]
            ),
            inputFixture: input
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-keyboard",
            adapters: [adapter],
            clock: ShortSleepRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        return (runtime, adapter, device.deviceID)
    }
}
