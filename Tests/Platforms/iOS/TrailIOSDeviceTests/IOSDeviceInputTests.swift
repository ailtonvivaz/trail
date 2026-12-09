import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime

/// A clock whose sleeps return at once, advancing its own reading: gestures run without waiting.
private final class ImmediateClock: RuntimeClock, Sendable {
    private let reading = Mutex<UInt64>(0)

    func now() -> UInt64 { reading.withLock { $0 } }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        reading.withLock { $0 = max($0, deadline) }
    }
}

@Suite("Physical iOS device input (I1-e, I1-g)", .timeLimit(.minutes(1)))
struct IOSDeviceInputTests {
    private static let phone = "00008130-001A2B3C4D5E6F78"
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: phone)

    private struct Rig {
        let server: FakeUSBMuxdServer
        let adapter: IOSDeviceAdapter
        let connection: IOSDeviceSessionConnection
        let generation: FakeGeneration

        func stop() async {
            _ = await connection.shutdown()
            _ = await adapter.shutdownAdapter()
            server.stop()
        }
    }

    private static func rig(lock: DeviceLockState? = .unlocked) async throws -> Rig {
        let server = try FakeUSBMuxdServer(devices: [.usb(1, phone)])
        let opener = FakeGenerationOpener(lock: lock)
        let adapter = IOSDeviceAdapter(
            lockdown: InputReadyLockdownReader(),
            generations: opener,
            presence: IOSDevicePresenceMonitor(
                client: USBMuxdClient(socketPath: server.path),
                reconnectDelay: .milliseconds(20)
            ),
            clock: ImmediateClock()
        )
        let device = try await adapter.resolveDevice(deviceID)
        let token = GenerationToken(
            daemonBootID: "daemon",
            deviceID: deviceID,
            bootIdentity: "boot",
            ordinal: 1,
            sessionID: "session-1"
        )
        let session = try await adapter.createSession(for: device, token: token, policy: RuntimePolicy())
        let connection = try #require(session as? IOSDeviceSessionConnection)
        return Rig(server: server, adapter: adapter, connection: connection, generation: try #require(opener.generations.first))
    }

    private static func point(_ x: Double, _ y: Double) throws -> NormalizedPoint {
        try NormalizedPoint(x: x, y: y)
    }

    private static func request(_ action: PlatformInputAction) -> PlatformInputActionRequest {
        PlatformInputActionRequest(actionID: "action-1", action: action)
    }

    @Test("Normalized points map to the portrait panel's 0...65535 units, clamped")
    func panelMapping() throws {
        #expect(IOSDevicePanelPoint(normalized: try Self.point(0, 0)) == IOSDevicePanelPoint(x: 0, y: 0))
        #expect(IOSDevicePanelPoint(normalized: try Self.point(1, 1)) == IOSDevicePanelPoint(x: 65535, y: 65535))
        #expect(IOSDevicePanelPoint(normalized: try Self.point(0.5, 0.25)) == IOSDevicePanelPoint(x: 32768, y: 16384))
    }

    @Test("A tap is down then up at the mapped panel point, and is reported as a performed touch")
    func tap() async throws {
        let rig = try await Self.rig()
        let target = try Self.point(0.5, 0.25)
        let result = try await rig.connection.performInput(Self.request(.physical(.tap(point: target))))
        let panel = IOSDevicePanelPoint(x: 32768, y: 16384)
        #expect(rig.generation.touches == [.init(phase: .down, point: panel), .init(phase: .up, point: panel)])
        #expect(result.touches == [PerformedTouch.tap(at: target)])
        await rig.stop()
    }

    @Test("A double tap is two taps")
    func doubleTap() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(Self.request(.physical(.doubleTap(point: try Self.point(0.1, 0.9)))))
        #expect(rig.generation.touches.map(\.phase) == [.down, .up, .down, .up])
        await rig.stop()
    }

    @Test("A long press holds the finger, then lifts it where it went down")
    func longPress() async throws {
        let rig = try await Self.rig()
        let duration = try InputDuration(milliseconds: 800)
        _ = try await rig.connection.performInput(
            Self.request(.physical(.longPress(point: try Self.point(0.5, 0.5), duration: duration)))
        )
        let panel = IOSDevicePanelPoint(x: 32768, y: 32768)
        #expect(rig.generation.touches == [.init(phase: .down, point: panel), .init(phase: .up, point: panel)])
        await rig.stop()
    }

    @Test("A drag is down at the start, moves ending at the target, then up there")
    func drag() async throws {
        let rig = try await Self.rig()
        let from = try Self.point(0.5, 0.8)
        let to = try Self.point(0.5, 0.2)
        let result = try await rig.connection.performInput(
            Self.request(.physical(.swipe(from: from, to: to, duration: try InputDuration(milliseconds: 160))))
        )
        let touches = rig.generation.touches
        #expect(touches.first == .init(phase: .down, point: IOSDevicePanelPoint(normalized: from)))
        #expect(touches.last == .init(phase: .up, point: IOSDevicePanelPoint(normalized: to)))
        let moves = touches.dropFirst().dropLast()
        #expect(moves.count == 10)
        #expect(moves.allSatisfy { $0.phase == .move })
        #expect(moves.last?.point == IOSDevicePanelPoint(normalized: to))
        // The finger travels monotonically up the screen.
        let ys = moves.map(\.point.y)
        #expect(ys == ys.sorted(by: >))
        #expect(result.touches.map(\.kind) == [.swipe])
        await rig.stop()
    }

    @Test("A drag with a hold waits before it moves")
    func dragWithHold() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(
            Self.request(.physical(.drag(
                from: try Self.point(0.2, 0.2),
                to: try Self.point(0.8, 0.8),
                holdDuration: try InputDuration(milliseconds: 500),
                moveDuration: try InputDuration(milliseconds: 32)
            )))
        )
        #expect(rig.generation.touches.map(\.phase) == [.down, .move, .move, .up])
        await rig.stop()
    }

    @Test("The mirror's live pointer maps began/moved/ended/cancelled to down/move/up/cancel")
    func interactivePointer() async throws {
        let rig = try await Self.rig()
        let phases: [InteractivePointerPhase] = [.began, .moved, .ended, .cancelled]
        for (index, phase) in phases.enumerated() {
            try await rig.connection.performInteractivePointer(
                InteractivePointerEvent(
                    gestureID: "g",
                    sequence: UInt64(index + 1),
                    phase: phase,
                    point: try Self.point(0.25, 0.75)
                )
            )
        }
        let panel = IOSDevicePanelPoint(x: 16384, y: 49151)
        #expect(rig.generation.touches == [
            .init(phase: .down, point: panel), .init(phase: .move, point: panel),
            .init(phase: .up, point: panel), .init(phase: .cancel, point: panel),
        ])
        await rig.stop()
    }

    @Test("A cancel with no finger down is harmless")
    func cancelWithoutFinger() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 0, with: .rejected("no contact"))
        try await rig.connection.performInteractivePointer(
            InteractivePointerEvent(gestureID: "g", sequence: 1, phase: .cancelled, point: try Self.point(0.5, 0.5))
        )
        await rig.stop()
    }

    @Test("An acknowledgement that never came is action_outcome_unknown and not retryable")
    func unknownOutcome() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 1, with: .timeout("no ack"))
        do {
            _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
            Issue.record("the tap succeeded")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.retryable == false)
        }
        await rig.stop()
    }

    @Test("A gesture cut off with the finger down lifts it")
    func cutGestureReleasesTheFinger() async throws {
        let rig = try await Self.rig()
        // down ok, first move times out
        rig.generation.failTouch(at: 1, with: .timeout("no ack"))
        _ = try? await rig.connection.performInput(
            Self.request(.physical(.swipe(
                from: try Self.point(0.5, 0.8),
                to: try Self.point(0.5, 0.2),
                duration: try InputDuration(milliseconds: 160)
            )))
        )
        #expect(rig.generation.touches.last?.phase == .cancel)
        await rig.stop()
    }

    @Test("A tunnel gone before anything was sent is device_disconnected and retryable")
    func disconnected() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 0, with: .tunnelLost("tunnel closed"))
        do {
            _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
            Issue.record("the tap succeeded")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(error.retryable)
            #expect(error.isDeviceDisconnection)
        }
        await rig.stop()
    }

    @Test("A tunnel lost between the phases of a gesture keeps the unknown outcome, marked disconnected")
    func disconnectedMidGesture() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 1, with: .tunnelLost("tunnel closed"))
        do {
            _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
            Issue.record("the tap succeeded")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.retryable == false)
            #expect(error.isDeviceDisconnection)
        }
        await rig.stop()
    }

    @Test("A service link dropped with the tunnel alive does not retire the Session")
    func serviceLinkLost() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 0, with: .unavailable("hid link dropped"))
        do {
            _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
            Issue.record("the tap succeeded")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.retryable)
            #expect(error.isGenerationIntact)
            #expect(!error.isDeviceDisconnection)
            #expect(error.details.first { $0.key == "reason" }?.value == "service_link_lost")
        }
        await rig.stop()
    }

    @Test("A service link dropped between the phases keeps the unknown outcome and the Session")
    func serviceLinkLostMidGesture() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 1, with: .unavailable("hid link dropped"))
        do {
            _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
            Issue.record("the tap succeeded")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.retryable == false)
            #expect(error.isGenerationIntact)
            #expect(!error.isDeviceDisconnection)
        }
        await rig.stop()
    }

    @Test("A tunnel gone is not marked intact, so the Session retires")
    func tunnelLostRetires() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 0, with: .tunnelLost("tunnel closed"))
        do {
            _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
            Issue.record("the tap succeeded")
        } catch let error as TrailError {
            #expect(!error.isGenerationIntact)
            #expect(error.isDeviceDisconnection)
        }
        await rig.stop()
    }

    @Test("A down the device refuses as a stale contact is released and sent again")
    func staleContact() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 0, with: .rejected("a contact is already down"))
        _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
        #expect(rig.generation.touches.map(\.phase) == [.down, .cancel, .down, .up])
        await rig.stop()
    }

    // MARK: Edge gestures (Indigo digitizer)

    @Test("The edge a contact begins on is the shared rule, one edge per contact, bottom first in a corner")
    func screenEdgeChoice() throws {
        #expect(IOSDeviceScreenEdge(ScreenEdges(startingAt: try Self.point(0.5, 1))) == .bottom)
        #expect(IOSDeviceScreenEdge(ScreenEdges(startingAt: try Self.point(0.85, 0))) == .top)
        #expect(IOSDeviceScreenEdge(ScreenEdges(startingAt: try Self.point(0, 0.5))) == .left)
        #expect(IOSDeviceScreenEdge(ScreenEdges(startingAt: try Self.point(1, 0.5))) == .right)
        #expect(IOSDeviceScreenEdge(ScreenEdges(startingAt: try Self.point(0.99, 0.99))) == .bottom)
        #expect(IOSDeviceScreenEdge(ScreenEdges(startingAt: try Self.point(0.5, 0.97))) == .none)
    }

    @Test("A swipe from the bottom edge goes, whole, through the digitizer marked bottom, and touches nothing")
    func swipeFromBottomEdge() async throws {
        let rig = try await Self.rig()
        let from = try Self.point(0.5, 1)
        let to = try Self.point(0.5, 0.4)
        _ = try await rig.connection.performInput(
            Self.request(.physical(.swipe(from: from, to: to, duration: try InputDuration(milliseconds: 160))))
        )
        let samples = rig.generation.digitizers
        #expect(rig.generation.touches.isEmpty)
        #expect(samples.allSatisfy { $0.edge == .bottom })
        #expect(samples.first == .init(phase: .start, point: IOSDevicePanelPoint(normalized: from), edge: .bottom))
        #expect(samples.last == .init(phase: .end, point: IOSDevicePanelPoint(normalized: to), edge: .bottom))
        #expect(samples.dropFirst().dropLast().allSatisfy { $0.phase == .move })
        await rig.stop()
    }

    @Test("A swipe from the top edge is marked top (Notification or Control Center)")
    func swipeFromTopEdge() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(
            Self.request(.physical(.swipe(
                from: try Self.point(0.85, 0),
                to: try Self.point(0.85, 0.6),
                duration: try InputDuration(milliseconds: 32)
            )))
        )
        #expect(rig.generation.digitizers.map(\.edge) == [.top, .top, .top, .top])
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("An edge swipe cut off mid-way ends its contact where it was, on the digitizer")
    func cutEdgeSwipeEnds() async throws {
        let rig = try await Self.rig()
        // start ok, first move times out
        rig.generation.failDigitizer(at: 1, with: .timeout("no ack"))
        _ = try? await rig.connection.performInput(
            Self.request(.physical(.swipe(
                from: try Self.point(0.5, 1),
                to: try Self.point(0.5, 0.4),
                duration: try InputDuration(milliseconds: 160)
            )))
        )
        let samples = rig.generation.digitizers
        #expect(samples.count == 3)
        #expect(samples.last?.phase == .end)
        #expect(samples.last?.edge == .bottom)
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("The mirror's pointer beginning on the bottom edge sends the whole contact through the digitizer")
    func pointerFromBottomEdge() async throws {
        let rig = try await Self.rig()
        let points = [try Self.point(0.5, 0.995), try Self.point(0.5, 0.7), try Self.point(0.5, 0.5)]
        let phases: [InteractivePointerPhase] = [.began, .moved, .ended]
        for (index, phase) in phases.enumerated() {
            try await rig.connection.performInteractivePointer(
                InteractivePointerEvent(gestureID: "edge", sequence: UInt64(index + 1), phase: phase, point: points[index])
            )
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.generation.digitizers.map(\.phase) == [.start, .move, .end])
        #expect(rig.generation.digitizers.allSatisfy { $0.edge == .bottom })
        // The next contact, away from the edges, is a plain touch again.
        try await rig.connection.performInteractivePointer(
            InteractivePointerEvent(gestureID: "plain", sequence: 1, phase: .began, point: try Self.point(0.5, 0.5))
        )
        #expect(rig.generation.touches.map(\.phase) == [.down])
        await rig.stop()
    }

    @Test("A cancelled edge contact of the mirror ends on the digitizer")
    func pointerEdgeCancel() async throws {
        let rig = try await Self.rig()
        for (index, phase) in [InteractivePointerPhase.began, .cancelled].enumerated() {
            try await rig.connection.performInteractivePointer(
                InteractivePointerEvent(gestureID: "edge", sequence: UInt64(index + 1), phase: phase, point: try Self.point(0.2, 0))
            )
        }
        #expect(rig.generation.digitizers.map(\.phase) == [.start, .end])
        #expect(rig.generation.digitizers.map(\.edge) == [.top, .top])
        await rig.stop()
    }

    // MARK: Home, buttons, keys (Indigo)

    private static func press(_ page: UInt16, _ usage: UInt16) -> [FakeEdge] {
        [FakeEdge(page: page, usage: usage, edge: .down), FakeEdge(page: page, usage: usage, edge: .up)]
    }

    @Test("Home is one press of the Consumer Home usage, and touches nothing")
    func home() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(Self.request(.physical(.home)))
        #expect(rig.generation.edges == Self.press(0x0C, 0x40))
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("Each hardware button presses its own usage", arguments: [
        (HardwareButton.volumeUp, UInt16(0x0C), UInt16(0xE9)),
        (.volumeDown, 0x0C, 0xEA),
        (.power, 0x0C, 0x30),
        (.action, 0x0B, 0x2D),
    ])
    func pressButton(button: HardwareButton, page: UInt16, usage: UInt16) async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(
            Self.request(.physical(.pressButton(button, hold: try InputDuration(milliseconds: 0))))
        )
        #expect(rig.generation.edges == Self.press(page, usage))
        await rig.stop()
    }

    @Test("A live hold sends only the edge asked for")
    func liveButtonEdge() async throws {
        let rig = try await Self.rig()
        try await rig.connection.performHardwareButton(.volumeUp, phase: .down)
        #expect(rig.generation.edges == [FakeEdge(page: 0x0C, usage: 0xE9, edge: .down)])
        await rig.stop()
    }

    @Test("Typing presses each key, holding Shift around a capital")
    func typeFocused() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(Self.request(.physical(.typeFocused(text: "aB"))))
        #expect(rig.generation.edges == Self.press(0x07, 0x04) + [
            FakeEdge(page: 0x07, usage: 0xE1, edge: .down),
            FakeEdge(page: 0x07, usage: 0x05, edge: .down),
            FakeEdge(page: 0x07, usage: 0x05, edge: .up),
            FakeEdge(page: 0x07, usage: 0xE1, edge: .up),
        ])
        await rig.stop()
    }

    @Test("Text the U.S. layout cannot type is refused before any key goes out")
    func untypeableText() async throws {
        let rig = try await Self.rig()
        await #expect(throws: TrailError(
            code: .inputUnsupported,
            message: "The physical iPhone's keyboard cannot type \"😀\": only the U.S. layout's characters and accented Latin letters can be typed.",
            details: [.init(key: "reason", value: "character_untypeable")]
        )) {
            _ = try await rig.connection.performInput(Self.request(.physical(.typeFocused(text: "a😀"))))
        }
        #expect(rig.generation.edges.isEmpty)
        await rig.stop()
    }

    @Test("A named key is one press of its usage")
    func pressKey() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(Self.request(.physical(.pressKey(.return))))
        #expect(rig.generation.edges == Self.press(0x07, 0x28))
        await rig.stop()
    }

    @Test("A key cut off while Shift is down releases Shift")
    func cutTypingReleasesModifiers() async throws {
        let rig = try await Self.rig()
        // Edge 0 is Shift down; edge 1 (the B down) never gets its acknowledgement.
        rig.generation.failEdge(at: 1, with: .timeout("no ack"))
        await #expect(throws: TrailError.self) {
            _ = try await rig.connection.performInput(Self.request(.physical(.typeFocused(text: "B"))))
        }
        #expect(rig.generation.edges == [
            FakeEdge(page: 0x07, usage: 0xE1, edge: .down),
            FakeEdge(page: 0x07, usage: 0x05, edge: .down),
            FakeEdge(page: 0x07, usage: 0xE1, edge: .cancel),
        ])
        await rig.stop()
    }

    @Test("App Switcher is Home pressed twice, and touches nothing")
    func appSwitcher() async throws {
        let rig = try await Self.rig()
        _ = try await rig.connection.performInput(Self.request(.physical(.appSwitcher)))
        #expect(rig.generation.edges == Self.press(0x0C, 0x40) + Self.press(0x0C, 0x40))
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("Back, shake and Camera Control have no channel: input_unsupported, nothing sent")
    func unsupported() async throws {
        let rig = try await Self.rig()
        let actions: [PlatformInputAction] = [
            .physical(.back(bestEffort: false)),
            .physical(.shake),
            .physical(.pressButton(.cameraControl, hold: try InputDuration(milliseconds: 0))),
        ]
        for action in actions {
            await #expect(throws: TrailError.self, "\(action)") {
                _ = try await rig.connection.performInput(Self.request(action))
            }
        }
        await #expect(throws: TrailError.self) {
            try await rig.connection.performHardwareButton(.cameraControl, phase: .down)
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.generation.edges.isEmpty)
        await rig.stop()
    }

    // MARK: Orientation (devicecontrol)

    @Test("Turning the device is one set request to the target, however far the turn is", arguments: [
        (DevicePhysicalOrientation.landscapeRight, [IOSDeviceOrientationRequest.setLandscapeRight]),
        (.landscapeLeft, [.setLandscapeLeft]),
        (.portraitUpsideDown, [.setPortraitUpsideDown]),
        (.portrait, [.setPortrait]),
    ])
    func setOrientation(target: DevicePhysicalOrientation, turns: [IOSDeviceOrientationRequest]) async throws {
        let rig = try await Self.rig()
        try await rig.connection.setDeviceOrientation(target)
        #expect(rig.generation.turns == turns)
        #expect(rig.generation.currentOrientation.nonFlatOrientation == target)
        await rig.stop()
    }

    @Test("The screen geometry carries how the device is held, after a turn too")
    func geometryCarriesOrientation() async throws {
        let rig = try await Self.rig()
        #expect(try await rig.connection.screenGeometry().devicePhysicalOrientation == .portrait)
        try await rig.connection.setDeviceOrientation(.landscapeLeft)
        #expect(try await rig.connection.screenGeometry().devicePhysicalOrientation == .landscapeLeft)
        #expect(try await rig.connection.screenGeometry().pixelSize == ScreenPixelSize(width: 1206, height: 2622))
        await rig.stop()
    }

    @Test("A device that answers a set without turning (rotation lock) is asked once and the error names the lock")
    func rotationLockRefusesTheTurn() async throws {
        let rig = try await Self.rig()
        rig.generation.currentOrientation = IOSDeviceOrientationState(
            orientation: .portrait, nonFlatOrientation: .portrait, locked: true
        )
        do {
            try await rig.connection.setDeviceOrientation(.landscapeRight)
            Issue.record("the device turned")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.message.contains("Portrait Orientation Lock"))
            // One ask only: the device keeps each refused request for when the lock goes off.
            #expect(rig.generation.turns == [.setLandscapeRight])
        }
        await rig.stop()
    }

    @Test("A device lying face up is set like any other: the request does not depend on where it is")
    func faceUpIsSetToo() async throws {
        let rig = try await Self.rig()
        rig.generation.currentOrientation = IOSDeviceOrientationState(
            orientation: .faceUp, nonFlatOrientation: .landscapeRight, locked: false
        )
        try await rig.connection.setDeviceOrientation(.portrait)
        #expect(rig.generation.turns == [.setPortrait])
        #expect(rig.generation.currentOrientation.nonFlatOrientation == .portrait)
        await rig.stop()
    }

    @Test("Touch reaches a locked device too, so the PIN can be entered through the mirror")
    func lockedDeviceTakesTouch() async throws {
        let rig = try await Self.rig(lock: .locked)
        _ = try await rig.connection.performInput(Self.request(.physical(.tap(point: try Self.point(0.5, 0.5)))))
        #expect(rig.generation.touches.count == 2)
        await rig.stop()
    }

    @Test("The touch JSON of the library decodes to the failure kinds")
    func touchAckJSON() throws {
        try IOSDeviceGenerationJSON.decodeTouchAck(Data(#"{"ok":true,"error":null}"#.utf8))
        for (kind, expected) in [
            ("unavailable", IOSDeviceInputFailure.unavailable("m")),
            ("timeout", .timeout("m")),
            ("rejected", .rejected("m")),
            ("other", .other("m")),
        ] {
            let json = Data(#"{"ok":false,"error":{"kind":"\#(kind)","message":"m"}}"#.utf8)
            #expect(throws: expected) { try IOSDeviceGenerationJSON.decodeTouchAck(json) }
        }
        // The library's proof of a lost tunnel beats the kind; an alive tunnel leaves it.
        let lost = Data(#"{"ok":false,"error":{"kind":"unavailable","message":"m","tunnel":"lost"}}"#.utf8)
        #expect(throws: IOSDeviceInputFailure.tunnelLost("m")) { try IOSDeviceGenerationJSON.decodeTouchAck(lost) }
        let alive = Data(#"{"ok":false,"error":{"kind":"unavailable","message":"m","tunnel":"alive"}}"#.utf8)
        #expect(throws: IOSDeviceInputFailure.unavailable("m")) { try IOSDeviceGenerationJSON.decodeTouchAck(alive) }
        #expect(throws: IOSDeviceInputFailure.self) { try IOSDeviceGenerationJSON.decodeTouchAck(Data("nope".utf8)) }
    }

    // MARK: Per-finger live pointer

    private static func frame(
        _ sequence: UInt64,
        _ contacts: [(UInt8, InteractivePointerPhase, Double)]
    ) throws -> InteractivePointerEvent {
        try InteractivePointerEvent(
            gestureID: "fingers",
            sequence: sequence,
            contacts: contacts.map { try InteractivePointerContact(id: $0.0, phase: $0.1, point: Self.point($0.2, 0.5)) }
        )
    }

    @Test("A second finger entering mid-gesture lifts the single finger and puts both down on report 0x09")
    func fingerEntersMidGesture() async throws {
        let rig = try await Self.rig()
        let frames = [
            try Self.frame(1, [(0, .began, 0.3)]),
            try Self.frame(2, [(0, .moved, 0.31)]),
            try Self.frame(3, [(0, .moved, 0.32), (1, .began, 0.7)]),
            try Self.frame(4, [(0, .moved, 0.33), (1, .moved, 0.69)]),
            try Self.frame(5, [(0, .ended, 0.33), (1, .ended, 0.69)]),
        ]
        for event in frames { try await rig.connection.performInteractivePointer(event) }
        #expect(rig.generation.touches.map(\.phase) == [.down, .move, .up])
        let reports = rig.generation.multitouchFrames
        #expect(reports.map { $0.map(\.id) } == [[1, 2], [1, 2], [1, 2]])
        #expect(reports.map { $0.map(\.touching) } == [[true, true], [true, true], [false, false]])
        await rig.stop()
    }

    @Test("A finger lifting while another keeps going is reported untouched once, then left out")
    func fingerLeavesAndOtherContinues() async throws {
        let rig = try await Self.rig()
        let frames = [
            try Self.frame(1, [(0, .began, 0.3), (1, .began, 0.7)]),
            try Self.frame(2, [(0, .moved, 0.31), (1, .ended, 0.7)]),
            try Self.frame(3, [(0, .moved, 0.32)]),
            try Self.frame(4, [(0, .ended, 0.32)]),
        ]
        for event in frames { try await rig.connection.performInteractivePointer(event) }
        #expect(rig.generation.touches.isEmpty)
        let reports = rig.generation.multitouchFrames
        #expect(reports.map { $0.map(\.id) } == [[1, 2], [1, 2], [1], [1]])
        #expect(reports.map { $0.map(\.touching) } == [[true, true], [true, false], [true], [false]])
        await rig.stop()
    }

    // MARK: Multi-touch (report 0x09)

    @Test("Multi-touch contacts preserve id, touching flag and portrait panel point")
    func multitouchContactContract() {
        let point = IOSDevicePanelPoint(x: 1234, y: 5678)
        let contact = IOSDeviceTouchContact(id: 2, touching: true, point: point)
        #expect(contact.id == 2)
        #expect(contact.touching)
        #expect(contact.point == point)
        #expect(contact == IOSDeviceTouchContact(id: 2, touching: true, point: IOSDevicePanelPoint(x: 1234, y: 5678)))
        #expect(contact != IOSDeviceTouchContact(id: 2, touching: false, point: point))
    }

    @Test("sendTouchContacts forwards frames to the generation and refuses after shutdown")
    func multitouchForwardsAndGatesOnShutdown() async throws {
        let rig = try await Self.rig()
        let frame = [
            IOSDeviceTouchContact(id: 2, touching: true, point: IOSDevicePanelPoint(x: 1000, y: 2000)),
            IOSDeviceTouchContact(id: 3, touching: true, point: IOSDevicePanelPoint(x: 5000, y: 6000)),
        ]
        try await rig.connection.sendTouchContacts(frame)
        #expect(rig.generation.multitouchFrames == [frame])

        await rig.stop()
        do {
            try await rig.connection.sendTouchContacts(frame)
            Issue.record("expected session_closed")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(error.details.first { $0.key == "reason" }?.value == "session_closed")
        }
    }

    @Test("A one-finger VoiceOver gesture goes out as the plain touch (down, moves, up), never as a 0x09 report")
    func oneFingerContactsUsePlainTouch() async throws {
        // VoiceOver reads a one-contact 0x09 report as a finger resting on the screen: `next` focused whatever sat
        // under the finger instead of moving on (B24). The plain touch is what it reads as a flick, a tap and a
        // double tap (iPhone, iOS 27.3).
        let rig = try await Self.rig()
        let start = IOSDevicePanelPoint(x: 13000, y: 32768)
        let end = IOSDevicePanelPoint(x: 52000, y: 32768)
        try await rig.connection.sendTouchContacts([.init(id: 2, touching: true, point: start)])
        try await rig.connection.sendTouchContacts([.init(id: 2, touching: true, point: end)])
        try await rig.connection.sendTouchContacts([.init(id: 2, touching: false, point: end)])
        let phases = rig.generation.touches.map(\.phase)
        #expect(phases == [.down, .move, .up])
        #expect(rig.generation.touches.first.map { abs(Int($0.point.x) - 13000) <= 1 && abs(Int($0.point.y) - 32768) <= 1 } == true)
        #expect(rig.generation.multitouchFrames.isEmpty)
        // A second gesture starts with its own down.
        try await rig.connection.sendTouchContacts([.init(id: 2, touching: true, point: start)])
        try await rig.connection.sendTouchContacts([.init(id: 2, touching: false, point: start)])
        #expect(rig.generation.touches.map(\.phase) == [.down, .move, .up, .down, .up])
        await rig.stop()
    }

    @Test("A lift with no finger down sends nothing: nothing lands that nobody asked for")
    func oneFingerLiftWithoutDownSendsNothing() async throws {
        let rig = try await Self.rig()
        try await rig.connection.sendTouchContacts([
            .init(id: 2, touching: false, point: IOSDevicePanelPoint(x: 100, y: 200))
        ])
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.generation.multitouchFrames.isEmpty)
        await rig.stop()
    }

    @Test("A one-finger frame that failed leaves no finger down: the next gesture starts with a down")
    func oneFingerFailedDownStartsFreshDown() async throws {
        let rig = try await Self.rig()
        rig.generation.failTouch(at: 0, with: .other("transient"))
        let down = IOSDeviceTouchContact(id: 2, touching: true, point: IOSDevicePanelPoint(x: 100, y: 200))
        await #expect(throws: (any Error).self) { try await rig.connection.sendTouchContacts([down]) }
        try await rig.connection.sendTouchContacts([down])
        // The failed down is released with a cancel (B33), then the next gesture begins with a fresh down.
        #expect(rig.generation.touches.map(\.phase) == [.down, .cancel, .down])
        await rig.stop()
    }

    @Test("sendTouchContacts applies failure containment consistently with touch")
    func multitouchFailureContainment() async throws {
        let frame = [
            IOSDeviceTouchContact(id: 2, touching: true, point: IOSDevicePanelPoint(x: 100, y: 200)),
            IOSDeviceTouchContact(id: 3, touching: true, point: IOSDevicePanelPoint(x: 300, y: 200)),
        ]

        do {
            let rig = try await Self.rig()
            rig.generation.failMultiTouch(at: 0, with: .tunnelLost("tunnel closed"))
            do {
                try await rig.connection.sendTouchContacts(frame)
                Issue.record("expected tunnelLost")
            } catch let error as TrailError {
                #expect(error.code == .deviceNotReady)
                #expect(error.isDeviceDisconnection)
                #expect(!error.isGenerationIntact)
            }
            await rig.stop()
        }

        do {
            let rig = try await Self.rig()
            rig.generation.failMultiTouch(at: 0, with: .unavailable("hid link dropped"))
            do {
                try await rig.connection.sendTouchContacts(frame)
                Issue.record("expected unavailable")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.retryable)
                #expect(error.isGenerationIntact)
                #expect(error.details.first { $0.key == "reason" }?.value == "service_link_lost")
            }
            await rig.stop()
        }

        do {
            let rig = try await Self.rig()
            rig.generation.failMultiTouch(at: 0, with: .timeout("no ack"))
            do {
                try await rig.connection.sendTouchContacts(frame)
                Issue.record("expected timeout")
            } catch let error as TrailError {
                #expect(error.code == .actionOutcomeUnknown)
                #expect(!error.retryable)
                #expect(error.isGenerationIntact)
            }
            await rig.stop()
        }

        do {
            let rig = try await Self.rig()
            rig.generation.failMultiTouch(at: 0, with: .rejected("bad frame"))
            do {
                try await rig.connection.sendTouchContacts(frame)
                Issue.record("expected rejected")
            } catch let error as TrailError {
                #expect(error.code == .internal)
                #expect(error.retryable)
                #expect(error.isGenerationIntact)
            }
            await rig.stop()
        }
    }

    @Test("Default protocol extensions throw unavailable when multi-touch is unsupported")
    func multitouchDefaultImplementations() async {
        let generation = MinimalGeneration()
        let connection = MinimalStateToolsConnection()
        let frame = [IOSDeviceTouchContact(id: 2, touching: true, point: IOSDevicePanelPoint(x: 0, y: 0))]

        await #expect(throws: IOSDeviceInputFailure.unavailable("Multi-touch is not supported by this generation.")) {
            try await generation.sendTouchContacts(frame)
        }
        await #expect(throws: IOSDeviceInputFailure.unavailable("Multi-touch is not available on this connection.")) {
            try await connection.sendTouchContacts(frame)
        }
    }
}

private final class MinimalGeneration: IOSDeviceGeneration {
    let info = IOSDeviceGenerationInfo(transport: .usb, rsdPort: 1, services: [], lockState: .unlocked)
    var isAlive: Bool { true }
    func ping() async throws {}
    func lockState() -> DeviceLockState? { .unlocked }
    func mediaStatus() async throws -> IOSDeviceMediaStatus { IOSDeviceMediaStatus(running: false, streams: []) }
    func openStream(
        clientSessionID: UUID,
        timeout: Duration,
        events: @escaping @Sendable (IOSDeviceStreamEvent) -> Void
    ) async throws -> any IOSDeviceStream { throw IOSDeviceMediaFailure.other("unused") }
    func stopMediaSession(clientSessionID: UUID) async throws {}
    func displayInfo() async throws -> IOSDeviceDisplayInfo {
        IOSDeviceDisplayInfo(widthPixels: 1206, heightPixels: 2622, scale: 3)
    }
    func captureScreenshotPNG() async throws -> Data { Data() }
    func touch(phase: IOSDeviceTouchPhase, point: IOSDevicePanelPoint) async throws {}
    func digitizer(phase: IOSDeviceDigitizerPhase, point: IOSDevicePanelPoint, edge: IOSDeviceScreenEdge) async throws {}
    func button(_ button: IOSDeviceButtonUsage, edge: IOSDeviceInputEdge) async throws {}
    func key(usage: UInt16, edge: IOSDeviceInputEdge) async throws {}
    func orientation(_ request: IOSDeviceOrientationRequest) async throws -> IOSDeviceOrientationState {
        IOSDeviceOrientationState(orientation: .portrait, nonFlatOrientation: .portrait, locked: false)
    }
    func close() async {}
}

private struct MinimalStateToolsConnection: IOSDeviceStateToolsConnection {
    var offeredServices: [String] { [] }
    func deviceServices() throws -> any IOSDeviceServices { throw IOSDeviceServiceFailure.unsupported("unused") }
    func locationServices() throws -> any IOSDeviceLocationServices {
        throw IOSDeviceServiceFailure.unsupported("unused")
    }
    func clipboardServices() throws -> any IOSDeviceClipboardServices {
        throw IOSDeviceServiceFailure.unsupported("unused")
    }
    func configurationServices() throws -> any IOSDeviceConfigurationServices {
        throw IOSDeviceServiceFailure.unsupported("unused")
    }
    func performanceServices() throws -> any IOSDevicePerformanceServices {
        throw IOSDeviceServiceFailure.unsupported("unused")
    }
}

private struct InputReadyLockdownReader: IOSLockdownReading {
    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        IOSLockdownValues(
            deviceName: "Test iPhone",
            productType: "iPhone17,1",
            productVersion: "27.3",
            passwordProtected: false,
            developerModeEnabled: true
        )
    }
}
