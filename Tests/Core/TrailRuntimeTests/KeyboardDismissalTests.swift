import Foundation
import Synchronization
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

/// An element action whose target the on-screen keyboard covers, on a device that can close it.
@Suite("Keyboard over an action's target", .timeLimit(.minutes(1)))
struct KeyboardDismissalTests {
    private static let applicationID = "com.example.app"

    @Test("A target nothing covers is grounded on the first read and the keyboard is left alone")
    func uncovered() async throws {
        let device = Device(screens: [])
        let first = try Self.snapshot(buttonY: 100, keyboard: true)

        let result = try await Self.ground(first, on: device)

        #expect(result.grounded == 100)
        #expect(result.snapshot == first)
        #expect(device.requests == 0)
    }

    @Test("A covered target closes the keyboard once and is resolved again on the screen at rest")
    func closesThenResolvesAgain() async throws {
        // The app moves the button up after the keyboard left: the last two reads agree.
        let device = Device(screens: [
            .success(try Self.snapshot(buttonY: 600, keyboard: true)),
            .success(try Self.snapshot(buttonY: 600, keyboard: false)),
            .success(try Self.snapshot(buttonY: 500, keyboard: false)),
            .success(try Self.snapshot(buttonY: 500, keyboard: false)),
        ])

        let result = try await Self.ground(try Self.snapshot(buttonY: 600, keyboard: true), on: device)

        #expect(result.grounded == 500)
        #expect(device.requests == 1)
        #expect(device.reads == 4)
    }

    @Test("A keyboard that was already closing needs no request: the target is resolved once it left")
    func alreadyClosing() async throws {
        let device = Device(asks: false, screens: [.success(try Self.snapshot(buttonY: 600, keyboard: false))])

        let result = try await Self.ground(try Self.snapshot(buttonY: 600, keyboard: true), on: device)

        #expect(result.grounded == 600)
        #expect(device.requests == 1)
    }

    @Test("A keyboard that stays is named in the refusal, with what to do, and is asked only once")
    func keyboardStays() async throws {
        let device = Device(screens: [.success(try Self.snapshot(buttonY: 600, keyboard: true))])

        let error = await #expect(throws: TrailError.self) {
            _ = try await Self.ground(try Self.snapshot(buttonY: 600, keyboard: true), on: device)
        }

        #expect(error?.code == .targetNotActionable)
        #expect(error?.message.hasPrefix("The keyboard covers the element and Trail could not close it") == true)
        #expect(error?.details.contains(.init(key: "reason", value: TapRefusalReason.covered)) == true)
        #expect(error?.details.contains(.init(key: "cause", value: "keyboard")) == true)
        #expect(device.requests == 1)
    }

    @Test("A target under another control is refused as before, with the keyboard left alone")
    func coveredByAnotherControl() async throws {
        let device = Device(screens: [])
        let covered = try Self.snapshot(buttonY: 600, keyboard: false, banner: true)

        let error = await #expect(throws: TrailError.self) {
            _ = try await Self.ground(covered, on: device)
        }

        #expect(error?.details.contains(.init(key: "cause", value: "Cookies")) == true)
        #expect(device.requests == 0)
    }

    @Test("A read that fails while the keyboard leaves is taken again")
    func transientRead() async throws {
        let rest = try Self.snapshot(buttonY: 600, keyboard: false)
        let device = Device(screens: [
            .failure(TrailError(code: .capabilityUnavailable, message: "Windows changed.", retryable: true)),
            .success(rest),
            .success(rest),
        ])

        let result = try await Self.ground(try Self.snapshot(buttonY: 600, keyboard: true), on: device)

        #expect(result.grounded == 600)
        #expect(device.requests == 1)
    }

    @Test("In a Session the keyboard closes first and the element is tapped once")
    func sessionTapsOnce() async throws {
        let (runtime, adapter, deviceID) = try Self.session()
        await adapter.setPerceptionSequence(
            [
                try Self.observation(buttonY: 600, keyboard: true),
                try Self.observation(buttonY: 600, keyboard: false),
            ],
            applicationID: Self.applicationID
        )
        let request = try InputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000001",
            action: .element(.tap(
                application: .identifier(Self.applicationID),
                query: ElementQuery(label: "Search")
            ))
        )

        _ = try await runtime.withSession(
            deviceID: deviceID,
            owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "keyboard",
                operation: "input.tap",
                correlationID: "keyboard"
            )
        ) { try await $0.performInput(request) }

        let inputs = await adapter.recordedEvents().filter { $0.stage == .input }.map(\.detail)
        #expect(inputs == ["keyboard:dismiss", "element:tap"])
        _ = await runtime.shutdown()
    }

    // MARK: Fixture

    /// The device under the action: what each read shows (the last one repeats) and how many times it
    /// was asked to close its keyboard.
    private final class Device: KeyboardDismissingInput, Sendable {
        private struct State {
            var screens: [Result<PerceptionSnapshot, TrailError>]
            var reads = 0
            var requests = 0
        }

        private let asks: Bool
        private let state: Mutex<State>

        init(asks: Bool = true, screens: [Result<PerceptionSnapshot, TrailError>]) {
            self.asks = asks
            state = Mutex(State(screens: screens))
        }

        var reads: Int { state.withLock { $0.reads } }
        var requests: Int { state.withLock { $0.requests } }

        func dismissKeyboard() async throws -> Bool {
            state.withLock { $0.requests += 1 }
            return asks
        }

        func read() throws -> PerceptionSnapshot {
            let screen = state.withLock { state -> Result<PerceptionSnapshot, TrailError>? in
                state.reads += 1
                return state.screens.count > 1 ? state.screens.removeFirst() : state.screens.first
            }
            guard let screen else { throw TrailError(code: .internal, message: "This test reads no screen.") }
            return try screen.get()
        }
    }

    /// Where the "Search" button was when it was grounded.
    private static func ground(
        _ snapshot: PerceptionSnapshot,
        on device: Device
    ) async throws -> (grounded: Double, snapshot: PerceptionSnapshot) {
        let query = try ElementQuery(label: "Search")
        return try await KeyboardDismissal(
            input: device,
            deadline: .max,
            clock: ShortSleepRuntimeClock(),
            willDismiss: {},
            capture: { try device.read() }
        ).ground(in: snapshot) {
            try ElementQueryResolver.resolve(query, in: $0).element.frameInScreenPoints.y
        }
    }

    private static func snapshot(
        buttonY: Double,
        keyboard: Bool,
        banner: Bool = false
    ) throws -> PerceptionSnapshot {
        try PerceptionSnapshotBuilder.build(
            observation: observation(buttonY: buttonY, keyboard: keyboard, banner: banner),
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: "snapshot",
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }

    /// The Android Runner's shape: the app's window, then the keyboard's as one leaf.
    private static func observation(
        buttonY: Double,
        keyboard: Bool,
        banner: Bool = false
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
        if banner {
            nodes.append(PlatformPerceptionNode(
                index: nodes.count, parentIndex: 0, role: .button, platformRole: "android.widget.Button",
                label: "Cookies", frameInScreenPoints: try ScreenRect(x: 0, y: 500, width: 400, height: 300),
                enabled: true
            ))
        }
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
        input.dismissKeyboard = { true }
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
