import Foundation
import Synchronization
import Testing
import TrailAndroidEmulatorControl
import TrailRuntime
@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

// Shapes and ids measured on `Trail_Fold_Study` (pixel_9_pro_fold, API 36).
private let innerID: UInt64 = 4_619_827_259_835_644_672
private let coverID: UInt64 = 4_619_827_551_948_147_201

@Suite("Android foldable displays (dumpsys parsing)")
struct AndroidFoldDisplayParsingTests {
    @Test("Two built-in panels, the lit one behind display 0 and its rotation")
    func parsesFoldedSnapshot() throws {
        let snapshot = AndroidDisplaySnapshot.parse(dumpsysDisplay: AndroidFoldFixtures.dumpsys(lit: .cover, rotation: 0))
        #expect(snapshot.builtInPanels.count == 2)
        #expect(snapshot.builtInPanels.contains(
            AndroidBuiltInPanel(physicalID: innerID, port: 0, nativePixelSize: try ScreenPixelSize(width: 2076, height: 2152))
        ))
        #expect(snapshot.builtInPanels.contains(
            AndroidBuiltInPanel(physicalID: coverID, port: 1, nativePixelSize: try ScreenPixelSize(width: 1080, height: 2424))
        ))
        #expect(snapshot.defaultDisplay?.physicalID == coverID)
        #expect(snapshot.defaultDisplay?.rotation == 0)
        #expect(snapshot.defaultDisplay?.realPixelSize == (try ScreenPixelSize(width: 1080, height: 2424)))
        #expect(snapshot.displayManagerDeviceState == 0)

        let layout = try #require(AndroidFoldPanelLayout(snapshot: snapshot))
        #expect(layout.cover.physicalID == coverID)
        #expect(layout.inner.physicalID == innerID)
        #expect(layout.panel(physicalID: coverID) == .cover)
        #expect(layout.panel(physicalID: 3) == nil, "A logical id is never a panel identity.")
    }

    @Test("The window manager's override wins: an opened, turned inner panel")
    func parsesTurnedInner() {
        let snapshot = AndroidDisplaySnapshot.parse(dumpsysDisplay: AndroidFoldFixtures.dumpsys(lit: .inner, rotation: 1))
        #expect(snapshot.defaultDisplay?.physicalID == innerID)
        #expect(snapshot.defaultDisplay?.rotation == 1)
        #expect(snapshot.defaultDisplay?.realPixelSize.width == 2152)
    }

    @Test("A phone or a host-cropped generic foldable profile has no fold layout")
    func singleDisplayHasNoLayout() {
        let snapshot = AndroidDisplaySnapshot.parse(dumpsysDisplay: AndroidFoldFixtures.singleDisplay)
        #expect(snapshot.builtInPanels.count == 1)
        #expect(AndroidFoldPanelLayout(snapshot: snapshot) == nil)
    }

    @Test("The committed device state, and both reads split from one shell round trip")
    func parsesCommittedState() {
        let output = AndroidFoldFixtures.guestOutput(lit: .cover, rotation: 0, state: (0, "CLOSED"))
        let reading = AndroidADBFoldGuestReader.reading(from: output)
        #expect(reading.committedState == AndroidCommittedDeviceState(identifier: 0, name: "CLOSED"))
        #expect(reading.snapshot.defaultDisplay?.physicalID == coverID)
        #expect(AndroidCommittedDeviceState.parse("cmd: Can't find service: device_state") == nil)
    }

    @Test("The lit panel's display: HWC port identity, native buffer and upright quarter turns")
    func displayForPanel() throws {
        let layout = AndroidFoldFixtures.layout
        let folded = try layout.display(for: .cover, rotation: 0)
        #expect(folded.identifier == 1)
        #expect(folded.panelCount == 2)
        #expect(folded.posture == .folded)
        #expect(folded.contentRotation == 0)
        // ROTATION_90 draws the interface a quarter turn clockwise on the panel.
        #expect(AndroidSingleDisplay.contentRotation(surfaceRotation: 1) == 3)
        #expect(AndroidSingleDisplay.contentRotation(surfaceRotation: 2) == 2)
        #expect(AndroidSingleDisplay.contentRotation(surfaceRotation: 3) == 1)
        let turned = try layout.display(for: .inner, rotation: 1)
        #expect(turned.identifier == 0)
        #expect(turned.posture == .unfolded)
        #expect(turned.contentRotation == 3)
        // The geometry contract accepts the turned inner panel's upright pixels.
        _ = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2152 / 2.4375, height: 2076 / 2.4375),
            pixelSize: ScreenPixelSize(width: 2152, height: 2076),
            scale: 2.4375,
            display: turned
        )
    }

    @Test("Poses Android can hold: the cover lights only near closed, so tent is unreachable")
    func poseReachability() {
        let ranges = AndroidFoldHingeRanges()
        #expect(!ranges.reaches(.tent))
        for pose in DevicePose.allCases where pose != .tent {
            #expect(ranges.reaches(pose), "\(pose)")
        }
        #expect(ranges.expectedPanel(atDegrees: 0) == .cover)
        #expect(ranges.expectedPanel(atDegrees: 32) == nil, "Hysteresis band: either panel.")
        #expect(ranges.expectedPanel(atDegrees: 110) == .inner)
    }

    @Test("The model rotation names the held orientation; tilted out of plane it says nothing")
    func modelRotationOrientation() throws {
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: -0.0, y: 0, z: 0) == .portrait)
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: 0, y: 0, z: 90) == .landscapeLeft)
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: 0, y: 0, z: 270) == .landscapeRight)
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: 0, y: 0, z: -90) == .landscapeRight)
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: 0, y: 0, z: 180) == .portraitUpsideDown)
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: 0, y: 0, z: 450) == .landscapeLeft)
        #expect(DevicePhysicalOrientation.androidEmulator(rotationX: -90, y: 0, z: 0) == nil)
        for held in [DevicePhysicalOrientation.portrait, .landscapeLeft, .landscapeRight, .portraitUpsideDown] {
            let z = try #require(held.androidEmulatorZDegrees)
            #expect(DevicePhysicalOrientation.androidEmulator(rotationX: 0, y: 0, z: z) == held)
        }
    }
}

@Suite("Android host fold controller (Emulator model + guest)", .timeLimit(.minutes(1)))
struct AndroidHostFoldControllerTests {
    @Test("A read: the guest's lit panel, the model's exact hinge and rotation, the matching pose")
    func readsClosed() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = Self.controller(device)
        let state = try await controller.state()
        #expect(state.posture == .folded)
        #expect(state.hingeAngleDegrees == 0)
        #expect(state.displayIdentifier == 1)
        #expect(state.panelCount == 2)
        #expect(state.orientation == .portrait)
        #expect(state.pose == .closed)
        #expect(await controller.isHostCaptureTrusted)
        await controller.close()
        await #expect(throws: TrailError.self) { _ = try await controller.state() }
    }

    @Test("A pose sweeps the hinge ease-out, waits for the inner panel and turns the device")
    func posesLaptop() async throws {
        let device = FakeFoldableEmulator(angle: 0, guestLagReads: 2)
        let controller = Self.controller(device)
        let state = try await controller.change(
            DeviceFoldChangeRequest(target: .pose(.laptop), sweepMilliseconds: 60)
        )
        #expect(state.posture == .unfolded)
        #expect(state.displayIdentifier == 0)
        #expect(state.hingeAngleDegrees == 110)
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .laptop)
        let hinge = device.hingeWrites
        #expect(hinge.count > 1, "A non-zero sweep plays intermediate angles.")
        #expect(hinge.last == 110)
        #expect(zip(hinge, hinge.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(device.rotationWrites == [AndroidEmulatorRotation(x: 0, y: 0, z: 90)])
        await controller.close()
    }

    @Test("Open leaves the device held as it is; an orientation asked for turns it")
    func openKeepsHolding() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = Self.controller(device)
        let open = try await controller.change(
            DeviceFoldChangeRequest(target: .pose(.open), sweepMilliseconds: 0)
        )
        #expect(open.pose == .open)
        #expect(device.rotationWrites.isEmpty, "Open names no orientation of its own.")
        let tall = try await controller.change(
            DeviceFoldChangeRequest(target: .pose(.open), orientation: .landscapeLeft, sweepMilliseconds: 0)
        )
        #expect(tall.pose == .open)
        #expect(tall.orientation == .landscapeLeft)
        #expect(device.rotationWrites == [AndroidEmulatorRotation(x: 0, y: 0, z: 90)])
        await controller.close()
    }

    @Test("Folding from open lights the cover; no sweep sends the target at once")
    func foldsClosed() async throws {
        let device = FakeFoldableEmulator(angle: 180)
        let controller = Self.controller(device)
        let state = try await controller.change(
            DeviceFoldChangeRequest(target: .posture(.folded), sweepMilliseconds: 0)
        )
        #expect(state.posture == .folded)
        #expect(device.hingeWrites == [0])
        #expect(device.rotationWrites.isEmpty, "A posture leaves the orientation as it is.")
        await controller.close()
    }

    @Test("Tent is refused before the hinge moves: Android never lights the cover half open")
    func tentUnreachable() async throws {
        let device = FakeFoldableEmulator(angle: 180)
        let controller = Self.controller(device)
        await #expect {
            _ = try await controller.change(DeviceFoldChangeRequest(target: .pose(.tent), sweepMilliseconds: 0))
        } throws: { error in
            let error = error as? TrailError
            return error?.code == .capabilityUnavailable
                && error?.details.contains(.init(key: "reason", value: "pose_unreachable")) == true
        }
        #expect(device.hingeWrites.isEmpty)
        await controller.close()
    }

    @Test("The fold state offers only the poses the Pixel Fold reaches: no tent")
    func supportedPosesLeaveOutTent() async throws {
        let device = FakeFoldableEmulator(angle: 180)
        let controller = Self.controller(device)
        let state = try await controller.state()
        #expect(state.supportedPoses == [.closed, .laptop, .book, .open])
        await controller.close()
    }

    @Test("A panel that never lights fails timeout, as on iOS")
    func panelNeverLights() async throws {
        let device = FakeFoldableEmulator(angle: 0, guestFrozen: true)
        let controller = Self.controller(device)
        await #expect {
            _ = try await controller.change(DeviceFoldChangeRequest(target: .posture(.unfolded), sweepMilliseconds: 0))
        } throws: { error in
            (error as? TrailError)?.code == .timeout
        }
        await controller.close()
    }

    @Test("A guest held in another device state is a divergence: host capture untrusted, fold refused")
    func divergence() async throws {
        let device = FakeFoldableEmulator(angle: 180)
        device.overrideLitPanel(.cover, state: (0, "CLOSED"))
        let controller = Self.controller(device)
        let state = try await controller.state()
        #expect(state.posture == .folded, "The guest's lit panel is the authority for the posture.")
        #expect(state.hingeAngleDegrees == 180)
        #expect(await controller.isHostCaptureTrusted == false)
        guard case let .diverged(divergence) = await controller.consistency else {
            Issue.record("Expected a divergence")
            return
        }
        #expect(divergence.committedState?.name == "CLOSED")
        #expect(divergence.expectedPanel == .inner)

        await #expect {
            _ = try await controller.change(DeviceFoldChangeRequest(target: .posture(.unfolded), sweepMilliseconds: 0))
        } throws: { error in
            let error = error as? TrailError
            return error?.code == .deviceNotReady
                && error?.details.contains(.init(key: "reason", value: "guest_device_state_diverged")) == true
        }
        #expect(device.hingeWrites.isEmpty)

        device.overrideLitPanel(nil, state: nil)
        _ = try await controller.state()
        #expect(await controller.isHostCaptureTrusted, "A guest back in step is trusted again.")
        await controller.close()
    }

    @Test("Geometry carries the lit panel's display, cached until the size or a change says otherwise")
    func decoratesGeometry() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = Self.controller(device)
        let folded = try await controller.decorate(Self.geometry(width: 1080, height: 2424))
        #expect(folded.display?.identifier == 1)
        #expect(folded.display?.posture == .folded)
        #expect(folded.display?.contentRotation == 0)
        #expect(folded.devicePhysicalOrientation == .portrait)
        _ = try await controller.decorate(Self.geometry(width: 1080, height: 2424))
        #expect(device.guestReads == 1, "The same size reuses the display read.")

        _ = try await controller.change(DeviceFoldChangeRequest(target: .pose(.open), orientation: .landscapeLeft, sweepMilliseconds: 0))
        let reads = device.guestReads
        let open = try await controller.decorate(Self.geometry(width: 2152, height: 2076))
        #expect(device.guestReads == reads + 1)
        #expect(open.display?.identifier == 0)
        #expect(open.display?.posture == .unfolded)
        #expect(open.display?.contentRotation == 3)
        #expect(open.devicePhysicalOrientation == .landscapeLeft)
        await controller.close()
    }

    @Test("A geometry the guest no longer shows is a retryable lit-panel change, not a wrong display")
    func decorateMismatchIsRetryable() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = Self.controller(device)
        await #expect {
            _ = try await controller.decorate(Self.geometry(width: 2076, height: 2152))
        } throws: { error in
            let error = error as? TrailError
            return error?.code == .deviceNotReady && error?.retryable == true
        }
        await controller.close()
    }

    @Test("Without the Emulator control (not started by Trail) geometry still names the panel")
    func noControlEndpoint() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let attempts = AttemptCounter()
        let controller = AndroidHostFoldController(
            layout: AndroidFoldFixtures.layout,
            serial: "emulator-5560",
            guest: device,
            control: {
                attempts.increment()
                throw TrailError(code: .capabilityUnavailable, message: "no token")
            },
            timing: Self.timing
        )
        let geometry = try await controller.decorate(Self.geometry(width: 1080, height: 2424, orientation: .portrait))
        #expect(geometry.display?.posture == .folded)
        #expect(geometry.devicePhysicalOrientation == .portrait, "The Runner's reading stands.")
        await #expect {
            _ = try await controller.state()
        } throws: { error in
            (error as? TrailError)?.code == .capabilityUnavailable
        }
        #expect(attempts.count == 1, "A missing token is not retried per read.")
        await controller.close()
    }

    @Test("Turning a foldable goes through the model rotation its poses hold")
    func setsOrientation() async throws {
        let device = FakeFoldableEmulator(angle: 180)
        let controller = Self.controller(device)
        try await controller.setOrientation(.landscapeRight)
        #expect(device.rotationWrites == [AndroidEmulatorRotation(x: 0, y: 0, z: -90)])
        #expect(try await controller.state().orientation == .landscapeRight)
        await controller.close()
    }

    @Test("The change signal: posture notifications after the first, and every change this Session makes")
    func changeSignal() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = Self.controller(device)
        let signals = SignalCounter()
        let changes = try await controller.changes()
        let counting = Task {
            for await _ in changes { signals.increment() }
            signals.finish()
        }
        defer { counting.cancel() }
        try await Self.eventually { device.postureSubscriptions == 1 }
        // The posture sent on subscription is the current state, not a change.
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(signals.count == 0)

        device.moveHingeOutside(to: 90)
        try await Self.eventually { signals.count >= 1 }

        let beforeDrive = signals.count
        try await controller.drive(.hinge(degrees: 100))
        try await Self.eventually { signals.count > beforeDrive }

        let beforeTurn = signals.count
        try await controller.setOrientation(.landscapeLeft)
        try await Self.eventually { signals.count > beforeTurn }

        let beforeChange = signals.count
        _ = try await controller.change(DeviceFoldChangeRequest(target: .posture(.folded), sweepMilliseconds: 0))
        try await Self.eventually { signals.count > beforeChange }

        await controller.close()
        try await Self.eventually { signals.isFinished }
    }

    @Test("Without the Emulator model there is no change signal")
    func changeSignalNeedsModel() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = AndroidHostFoldController(
            layout: AndroidFoldFixtures.layout,
            serial: "emulator-5560",
            guest: device,
            control: {
                throw TrailError(code: .capabilityUnavailable, message: "No gRPC token for this Emulator.")
            },
            timing: Self.timing
        )
        await #expect(throws: TrailError.self) { _ = try await controller.changes() }
        await controller.close()
    }

    static func eventually(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0 ..< 4_000 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(condition())
    }

    @Test("A hinge drive is applied at once without waiting for a panel")
    func drivesHinge() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = Self.controller(device)
        try await controller.drive(.hinge(degrees: 75))
        #expect(device.hingeWrites == [75])
        #expect(device.guestReads == 0)
        await controller.close()
    }

    static let timing = AndroidHostFoldController.Timing(
        panelSettleTimeoutNanoseconds: 300_000_000,
        pollNanoseconds: 5_000_000,
        sweepFrameNanoseconds: 5_000_000,
        hingeReachToleranceDegrees: 0.5,
        divergenceConfirmSeconds: 0.05
    )

    static func controller(_ device: FakeFoldableEmulator) -> AndroidHostFoldController {
        AndroidHostFoldController(
            layout: AndroidFoldFixtures.layout,
            serial: "emulator-5560",
            guest: device,
            control: { device },
            timing: timing
        )
    }

    static func geometry(
        width: Int,
        height: Int,
        orientation: DevicePhysicalOrientation? = nil
    ) throws -> ScreenGeometry {
        let scale = 2.4375
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width) / scale,
                height: Double(height) / scale
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: scale,
            devicePhysicalOrientation: orientation
        )
    }
}

/// An Emulator model and its guest: the guest lights the cover below 30° and the inner panel
/// above 35° (hysteresis), turns its interface with the model's z rotation, and can lag a few
/// reads behind the model, be frozen, or be held in another device state.
final class FakeFoldableEmulator: AndroidEmulatorFoldControlling, AndroidFoldGuestReader, @unchecked Sendable {
    private struct State {
        var angle: Double
        var rotation = AndroidEmulatorRotation(x: 0, y: 0, z: 0)
        var lit: AndroidFoldPanel
        var lagRemaining = 0
        var override: (panel: AndroidFoldPanel, state: (Int, String))?
        var hingeWrites: [Double] = []
        var rotationWrites: [AndroidEmulatorRotation] = []
        var guestReads = 0
        var postureStreams: [AsyncThrowingStream<AndroidEmulatorPosture?, any Error>.Continuation] = []
    }

    private let state: Mutex<State>
    private let guestLagReads: Int
    private let guestFrozen: Bool

    init(angle: Double, guestLagReads: Int = 0, guestFrozen: Bool = false) {
        state = Mutex(State(angle: angle, lit: angle < 30 ? .cover : .inner))
        self.guestLagReads = guestLagReads
        self.guestFrozen = guestFrozen
    }

    var hingeWrites: [Double] { state.withLock { $0.hingeWrites } }
    var rotationWrites: [AndroidEmulatorRotation] { state.withLock { $0.rotationWrites } }
    var guestReads: Int { state.withLock { $0.guestReads } }

    func overrideLitPanel(_ panel: AndroidFoldPanel?, state value: (Int, String)?) {
        state.withLock { state in
            if let panel, let value { state.override = (panel, value) } else { state.override = nil }
        }
    }

    // MARK: Model

    func hingeAngle() async throws -> Double { state.withLock { $0.angle } }

    func setHingeAngle(_ degrees: Double) async throws {
        state.withLock { state in
            state.angle = degrees
            state.hingeWrites.append(degrees)
            state.lagRemaining = guestLagReads
        }
    }

    func posture() async throws -> AndroidEmulatorPosture? {
        let angle = state.withLock { $0.angle }
        return angle < 30 ? .closed : angle < 150 ? .halfOpened : .opened
    }

    func setPosture(_ posture: AndroidEmulatorPosture) async throws {
        Issue.record("The controller moves the hinge, never the posture.")
    }

    func rotation() async throws -> AndroidEmulatorRotation { state.withLock { $0.rotation } }

    func setRotation(_ rotation: AndroidEmulatorRotation) async throws {
        state.withLock { state in
            state.rotation = rotation
            state.rotationWrites.append(rotation)
        }
    }

    /// The current posture on subscription, then each `notifyPosture` (the Emulator's
    /// `streamNotification`).
    func postureChanges() -> AsyncThrowingStream<AndroidEmulatorPosture?, any Error> {
        let (stream, continuation) = AsyncThrowingStream<AndroidEmulatorPosture?, any Error>.makeStream()
        let angle = state.withLock { state in
            state.postureStreams.append(continuation)
            return state.angle
        }
        continuation.yield(Self.posture(atDegrees: angle))
        return stream
    }

    /// The hinge moved outside Trail (the Emulator's own window): the model notifies the posture.
    func moveHingeOutside(to degrees: Double) {
        let streams = state.withLock { state in
            state.angle = degrees
            return state.postureStreams
        }
        streams.forEach { $0.yield(Self.posture(atDegrees: degrees)) }
    }

    var postureSubscriptions: Int { state.withLock { $0.postureStreams.count } }

    private static func posture(atDegrees angle: Double) -> AndroidEmulatorPosture {
        angle < 30 ? .closed : angle < 150 ? .halfOpened : .opened
    }


    // MARK: Guest

    func read() async throws -> AndroidFoldGuestReading {
        let (lit, rotation, committed) = state.withLock { state -> (AndroidFoldPanel, Int, (Int, String)) in
            state.guestReads += 1
            if !guestFrozen {
                if state.lagRemaining > 0 {
                    state.lagRemaining -= 1
                } else if state.angle < 30 {
                    state.lit = .cover
                } else if state.angle > 35 {
                    state.lit = .inner
                }
            }
            if let override = state.override {
                return (override.panel, 0, override.state)
            }
            let z = Int(state.rotation.z.rounded())
            let rotation = state.lit == .cover ? 0 : ((z / 90) % 4 + 4) % 4
            let committed: (Int, String) = state.angle < 30
                ? (0, "CLOSED")
                : state.angle < 150 ? (1, "HALF_OPENED") : (2, "OPENED")
            return (state.lit, rotation, committed)
        }
        return AndroidADBFoldGuestReader.reading(
            from: AndroidFoldFixtures.guestOutput(lit: lit, rotation: rotation, state: committed)
        )
    }
}

/// How many change signals arrived, and whether the stream ended.
final class SignalCounter: Sendable {
    private let state = Mutex((count: 0, finished: false))
    func increment() { state.withLock { $0.count += 1 } }
    func finish() { state.withLock { $0.finished = true } }
    var count: Int { state.withLock { $0.count } }
    var isFinished: Bool { state.withLock { $0.finished } }
}

final class AttemptCounter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

enum AndroidFoldFixtures {
    static let layout = AndroidFoldPanelLayout(
        inner: AndroidBuiltInPanel(physicalID: innerID, port: 0, nativePixelSize: try! ScreenPixelSize(width: 2076, height: 2152)),
        cover: AndroidBuiltInPanel(physicalID: coverID, port: 1, nativePixelSize: try! ScreenPixelSize(width: 1080, height: 2424))
    )

    static func guestOutput(lit: AndroidFoldPanel, rotation: Int, state: (Int, String)) -> String {
        """
        Committed state: DeviceState{identifier=\(state.0), name='\(state.1)', app_accessible=true, cancel_when_requester_not_on_top=false}
        \(AndroidADBFoldGuestReader.separator)
        \(dumpsys(lit: lit, rotation: rotation))
        """
    }

    /// Trimmed from the real `dumpsys display` of `Trail_Fold_Study`.
    static func dumpsys(lit: AndroidFoldPanel, rotation: Int) -> String {
        let litID = lit == .cover ? coverID : innerID
        let offID = lit == .cover ? innerID : coverID
        let litPort = lit == .cover ? 1 : 0
        let native = lit == .cover ? (1080, 2424) : (2076, 2152)
        let real = rotation % 2 == 1 ? (native.1, native.0) : native
        return """
        Display Devices: size=2
        -----------------------
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:\(innerID)", 2076 x 2152, modeId 1, renderFrameRate 60.000004, density 390, 390.0 x 390.0 dpi, cutout DisplayCutout{insets=Rect(0, 136 - 0, 0) cutoutPathParserInfo={CutoutPathParserInfo{displayWidth=2076 displayHeight=2152 rotation={0} scale={1.0}}}}, touch INTERNAL, rotation 0, type INTERNAL, address {port=0, model=0x401cec6a7a2b7b}, deviceProductInfo DeviceProductInfo{name=EMU_display_0}}
            mUniqueId=local:\(innerID)
            mState=\(lit == .inner ? "ON" : "OFF")
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:\(coverID)", 1080 x 2424, modeId 2, renderFrameRate 53.333332, density 390, 390.0 x 390.0 dpi, touch INTERNAL, rotation 0, type INTERNAL, address {port=1, model=0x401cecae7d6e8a}, deviceProductInfo DeviceProductInfo{name=EMU_display_1}}
            mUniqueId=local:\(coverID)
            mState=\(lit == .cover ? "ON" : "OFF")
          mDeviceState=\(lit == .cover ? 0 : 2)
          Logical Displays: size=2
          Display 0:
            mDisplayId=0
            mPrimaryDisplayDevice=Built-in Screen(local:\(litID))
            mIsEnabled=true
            mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, displayGroupId 0, FLAG_SECURE, real \(native.0) x \(native.1), largest app \(native.0) x \(native.1), rotation 0, state ON, type INTERNAL, uniqueId "local:\(litID)", address {port=\(litPort)}}
            mOverrideDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, displayGroupId 0, FLAG_SECURE, real \(real.0) x \(real.1), largest app 2424 x 2424, rotation \(rotation), state ON, density 390 (390.0 x 390.0) dpi, type INTERNAL, uniqueId "local:\(litID)", address {port=\(litPort)}}
          Display 3:
            mDisplayId=3
            mPrimaryDisplayDevice=Built-in Screen(local:\(offID))
            mIsEnabled=false
            mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 3, real 2076 x 2152, rotation 0, state OFF, type INTERNAL}
            mOverrideDisplayInfo=null
        """
    }

    static let singleDisplay = """
    Display Devices: size=1
      DisplayDeviceInfo{"Built-in Screen": uniqueId="local:4619827259835644672", 1768 x 2208, modeId 1, density 420, touch INTERNAL, rotation 0, type INTERNAL, address {port=0, model=0x401cec6a7a2b7b}}
      Display 0:
        mPrimaryDisplayDevice=Built-in Screen(local:4619827259835644672)
        mOverrideDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, real 1768 x 2208, rotation 0, state ON, density 420 (420.0 x 420.0) dpi}
    """
}

@Suite("Android Session fold capability")
struct AndroidSessionFoldTests {
    @Test("A foldable Session's geometry names the lit panel, folds and turns through the model, and closes it")
    func foldableSession() async throws {
        let device = FakeFoldableEmulator(angle: 0)
        let controller = AndroidHostFoldControllerTests.controller(device)
        let connection = try Self.connection(
            executor: FoldSessionADBExecutor(dumpsys: AndroidFoldFixtures.dumpsys(lit: .cover, rotation: 0)),
            fold: controller
        )
        let geometry = try await connection.screenGeometry()
        #expect(geometry.display?.identifier == 1)
        #expect(geometry.posture == .folded)
        #expect(geometry.devicePhysicalOrientation == .portrait)
        #expect(try await connection.foldState().pose == .closed)
        let state = try await connection.changeFold(
            DeviceFoldChangeRequest(target: .pose(.book), sweepMilliseconds: 0)
        )
        #expect(state.pose == .book)
        try await connection.setDeviceOrientation(.landscapeLeft)
        #expect(device.rotationWrites.last == AndroidEmulatorRotation(x: 0, y: 0, z: 90))
        _ = await connection.shutdown()
        await #expect(throws: TrailError.self, "The fold stops with the Session.") {
            _ = try await controller.state()
        }
    }

    @Test("A single-display device answers the fold with capability_unavailable")
    func singleDisplaySession() async throws {
        let connection = try Self.connection(
            executor: FoldSessionADBExecutor(dumpsys: AndroidFoldFixtures.singleDisplay),
            fold: nil
        )
        await #expect {
            _ = try await connection.foldState()
        } throws: { error in
            let error = error as? TrailError
            return error?.code == .capabilityUnavailable
                && error?.details.contains(.init(key: "reason", value: "single_built_in_display")) == true
        }
        // One panel: its display carries the interface's turn, never a posture.
        let display = try await connection.screenGeometry().display
        #expect(display?.panelCount == 1 && display?.posture == nil)
        _ = await connection.shutdown()
    }

    @Test("Setup probes the guest once: two built-in panels make a foldable, one does not")
    func probe() async throws {
        let foldable = FoldSessionADBExecutor(
            dumpsys: AndroidFoldFixtures.guestOutput(lit: .cover, rotation: 0, state: (0, "CLOSED"))
        )
        let reader = AndroidADBFoldGuestReader(
            adbPath: "adb", serial: "emulator-5560", commandExecutor: foldable, timeoutNanoseconds: 1_000_000_000
        )
        #expect(await AndroidFoldLayoutProbe.probe(reader, serial: "emulator-5560") == AndroidFoldFixtures.layout)
        #expect(await foldable.commands.first?.arguments == [
            "-s", "emulator-5560", "shell", AndroidADBFoldGuestReader.shellScript,
        ])
        let phone = AndroidADBFoldGuestReader(
            adbPath: "adb",
            serial: "emulator-5554",
            commandExecutor: FoldSessionADBExecutor(dumpsys: AndroidFoldFixtures.singleDisplay),
            timeoutNanoseconds: 1_000_000_000
        )
        #expect(await AndroidFoldLayoutProbe.probe(phone, serial: "emulator-5554") == nil)
        let failing = AndroidADBFoldGuestReader(
            adbPath: "adb",
            serial: "emulator-5554",
            commandExecutor: FoldSessionADBExecutor(dumpsys: "", exitCode: 1),
            timeoutNanoseconds: 1_000_000_000
        )
        #expect(await AndroidFoldLayoutProbe.probe(failing, serial: "emulator-5554") == nil)
    }

    static func connection(
        executor: FoldSessionADBExecutor,
        fold: AndroidHostFoldController?
    ) throws -> AndroidEmulatorSessionConnection {
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Trail_Fold_Study")
        let token = GenerationToken(
            daemonBootID: "daemon-fold",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-fold"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5560",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: executor),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000
        )
        return AndroidEmulatorSessionConnection(
            connection: nil,
            cleanup: cleanup,
            screenshotCapturer: AndroidScreenshotCapturer(),
            adbPath: "adb",
            serial: "emulator-5560",
            screenshotDeadlineNanoseconds: 1_000_000_000,
            streamHub: LockedFakeHub(),
            commandExecutor: executor,
            fold: fold
        )
    }
}

actor FoldSessionADBExecutor: AndroidCommandExecuting {
    private let dumpsys: String
    private let exitCode: Int32
    private(set) var commands: [AndroidCommand] = []

    init(dumpsys: String, exitCode: Int32 = 0) {
        self.dumpsys = dumpsys
        self.exitCode = exitCode
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        commands.append(command)
        let arguments = command.arguments.joined(separator: " ")
        let output = arguments.contains("dumpsys display") ? dumpsys
            : arguments.contains("sys.boot_completed") ? "1\n" : ""
        if arguments.contains("pidof") {
            return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "")
        }
        return AndroidCommandResult(termination: .exited(exitCode), standardOutput: output, standardError: "")
    }
}

// MARK: - Live (opt-in)

private let liveGuestSerial = ProcessInfo.processInfo.environment["TRAIL_LIVE_ANDROID_FOLD_GUEST_SERIAL"]
private let liveFoldSerial = ProcessInfo.processInfo.environment["TRAIL_LIVE_ANDROID_FOLD_SERIAL"]

private func liveADBPath() -> String {
    let environment = ProcessInfo.processInfo.environment
    let sdk = environment["ANDROID_HOME"] ?? environment["ANDROID_SDK_ROOT"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk").path
    return URL(fileURLWithPath: sdk).appendingPathComponent("platform-tools/adb").path
}

private func liveGuest(_ serial: String) -> AndroidADBFoldGuestReader {
    AndroidADBFoldGuestReader(
        adbPath: liveADBPath(),
        serial: serial,
        commandExecutor: AndroidSubprocessCommandExecutor(),
        timeoutNanoseconds: 10_000_000_000
    )
}

/// Read-only: `TRAIL_LIVE_ANDROID_FOLD_GUEST_SERIAL=emulator-5560 swift test --filter AndroidFoldGuestLive`.
@Suite("Android fold guest live (read-only)", .enabled(if: liveGuestSerial != nil))
struct AndroidFoldGuestLiveTests {
    @Test("A Pixel Fold guest lists two panels and the lit one, in one ADB round trip")
    func readsGuest() async throws {
        let serial = try #require(liveGuestSerial)
        let started = ContinuousClock.now
        let reading = try await liveGuest(serial).read()
        let elapsed = ContinuousClock.now - started
        let layout = try #require(AndroidFoldPanelLayout(snapshot: reading.snapshot))
        let lit = try #require(reading.snapshot.defaultDisplay)
        #expect(layout.panel(physicalID: lit.physicalID) != nil)
        #expect(reading.committedState != nil)
        print("android-fold-guest-live layout=\(layout) lit=\(lit) state=\(String(describing: reading.committedState)) elapsed=\(elapsed)")
    }
}

/// WRITES hinge and rotation: `TRAIL_LIVE_ANDROID_FOLD_SERIAL=emulator-5560 swift test --filter
/// AndroidHostFoldLive`, only on a Trail-started Emulator (token) no daemon is driving.
@Suite("Android host fold controller live (writes hinge, rotation)", .enabled(if: liveFoldSerial != nil), .serialized)
struct AndroidHostFoldLiveTests {
    @Test("Closed, laptop, open tall, book; tent refused; the guest stays in step")
    func posesOnPixelFold() async throws {
        let serial = try #require(liveFoldSerial)
        let guest = liveGuest(serial)
        let layout = try #require(await AndroidFoldLayoutProbe.probe(guest, serial: serial))
        let controller = AndroidHostFoldController(layout: layout, serial: serial, guest: guest) {
            guard let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(serial: serial) else {
                throw TrailError(code: .capabilityUnavailable, message: "no endpoint")
            }
            return try AndroidEmulatorConnection(endpoint: endpoint)
        }
        let closed = try await controller.change(DeviceFoldChangeRequest(target: .pose(.closed)))
        #expect(closed.posture == .folded)
        #expect(closed.pose == .closed)
        let laptop = try await controller.change(DeviceFoldChangeRequest(target: .pose(.laptop)))
        #expect(laptop.posture == .unfolded)
        #expect(laptop.pose == .laptop)
        let tall = try await controller.change(DeviceFoldChangeRequest(target: .pose(.open), orientation: .landscapeLeft, sweepMilliseconds: 300))
        #expect(tall.pose == .open)
        #expect(tall.orientation == .landscapeLeft)
        await #expect(throws: TrailError.self) {
            _ = try await controller.change(DeviceFoldChangeRequest(target: .pose(.tent)))
        }
        let state = try await controller.state()
        #expect(await controller.isHostCaptureTrusted)
        let book = try await controller.change(DeviceFoldChangeRequest(target: .pose(.book), sweepMilliseconds: 300))
        #expect(book.pose == .book)
        print("android-host-fold-live closed=\(closed) laptop=\(laptop) tall=\(tall) state=\(state) book=\(book)")
        await controller.close()
    }
}
