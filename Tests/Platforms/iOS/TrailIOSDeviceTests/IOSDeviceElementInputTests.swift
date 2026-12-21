import CoreGraphics
import TrailIOSShared
import Foundation
import Synchronization
import Testing
import TrailIOSAccessibility
import TrailRuntime

@testable import TrailIOSDevice

/// A clock whose sleeps return at once, advancing its own reading: gestures and focus waits run without waiting.
final class ElementImmediateClock: RuntimeClock, Sendable {
    private let reading = Mutex<UInt64>(0)

    func now() -> UInt64 { reading.withLock { $0 } }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        reading.withLock { $0 = max($0, deadline) }
    }
}

/// A connection over a fake generation and a scripted accessibility service with one small screen: a button, an
/// email field, a password field, and a banner that covers the button when asked.
final class ElementInputRig: @unchecked Sendable {
    static let udid = "00008130-001A2B3C4D5E6F78"
    static let bundleID = "com.example.app"
    static let bundlePath = "/private/var/containers/Bundle/Application/ABC/Example.app"
    static let appPID: UInt32 = 4242
    // swiftlint:disable:next force_try
    static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)

    struct Frames {
        var root: CGRect
        var pay: CGRect
        var email: CGRect
        var password: CGRect
        var banner: CGRect
        var far: CGRect

        static let portrait = Frames(
            root: CGRect(x: 0, y: 0, width: 402, height: 874),
            pay: CGRect(x: 20, y: 100, width: 120, height: 44),
            email: CGRect(x: 20, y: 300, width: 300, height: 40),
            password: CGRect(x: 20, y: 360, width: 300, height: 40),
            banner: CGRect(x: 0, y: 80, width: 402, height: 100),
            far: CGRect(x: 20, y: 1000, width: 100, height: 44))
        static let landscape = Frames(
            root: CGRect(x: 0, y: 0, width: 874, height: 402),
            pay: CGRect(x: 100, y: 50, width: 120, height: 44),
            email: CGRect(x: 100, y: 150, width: 300, height: 40),
            password: CGRect(x: 100, y: 200, width: 300, height: 40),
            banner: CGRect(x: 0, y: 30, width: 874, height: 100),
            far: CGRect(x: 100, y: 900, width: 100, height: 44))
    }

    let connection: IOSDeviceSessionConnection
    let generation: FakeGeneration
    let ax: FakeRemoteAXService
    let frames: Frames
    private final class Flag: Sendable { let on = Mutex(false) }
    private let overlay = Flag()

    init(
        landscape: Bool = false, fieldStartsFocused: Bool = false, locked: Bool = false,
        voiceOver: Bool = false, voiceOverReadsHostTouch: Bool = true
    ) {
        let frames = landscape ? Frames.landscape : Frames.portrait
        self.frames = frames
        let generation = FakeGeneration(transport: .usb, lock: locked ? .locked : .unlocked, events: { _ in })
        if landscape {
            generation.currentOrientation = IOSDeviceOrientationState(
                orientation: .landscapeLeft, nonFlatOrientation: .landscapeLeft, locked: false)
        }
        let services = FakeIOSDeviceServices(
            .init(
                apps: [IOSDeviceInstalledApp(bundleIdentifier: Self.bundleID, name: "Example", path: Self.bundlePath)],
                foregroundProcesses: [
                    IOSDeviceForegroundProcess(
                        pid: Self.appPID, name: "Example",
                        realAppName: Self.bundlePath + "/Example", isApplication: true, foregroundRunning: true)
                ],
                // The configuration service's answer to getvoiceover.
                invokeOutput: try! PropertyListSerialization.data(
                    fromPropertyList: ["voiceOverConfiguration": ["enabled": voiceOver]], format: .binary, options: 0)))
        let ax = FakeRemoteAXService(pid: Int64(Self.appPID))
        func frame(_ rect: CGRect) -> (Double, Double, Double, Double) {
            (rect.minX, rect.minY, rect.width, rect.height)
        }
        ax.add(
            1,
            .init(
                label: "Example", frame: frame(frames.root), children: [2, 4, 5],
                automationType: Int64(IOSAutomationElementType.application.rawValue)))
        ax.add(
            2,
            .init(
                label: "Pay", identifier: "pay", frame: frame(frames.pay),
                automationType: Int64(IOSAutomationElementType.button.rawValue)))
        var email = FakeRemoteAXService.Element(
            label: "Email", identifier: "email", frame: frame(frames.email),
            automationType: Int64(IOSAutomationElementType.textField.rawValue))
        email.traits = 1 << 21
        email.value = "old"
        email.isFocusedProvider = { [generation] in fieldStartsFocused || !generation.touches.isEmpty }
        ax.add(4, email)
        ax.add(
            5,
            .init(
                label: "Password", identifier: "password", frame: frame(frames.password),
                automationType: Int64(IOSAutomationElementType.secureTextField.rawValue), value: "hidden"))
        ax.add(
            7,
            .init(
                label: "Banner", frame: frame(frames.banner),
                automationType: Int64(IOSAutomationElementType.button.rawValue)))
        ax.add(
            8,
            .init(
                label: "Far", identifier: "far", frame: frame(frames.far),
                automationType: Int64(IOSAutomationElementType.button.rawValue)))
        ax.setAppRoot(1)
        generation.attach(services: services)
        generation.attach(remoteAX: ax)
        let clock = ElementImmediateClock()
        let connection = IOSDeviceSessionConnection(
            deviceID: Self.deviceID,
            udid: Self.udid,
            generation: generation,
            lockSignals: IOSSignalBroadcast(),
            screenStream: IOSDeviceScreenStreamHub(
                generation: generation,
                deviceID: Self.deviceID,
                marker: IOSDeviceMediaMarker(directory: nil, udid: Self.udid),
                clock: clock,
                screenGeometry: {
                    try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: Self.deviceID)
                }
            ),
            clock: clock,
            onShutdown: {},
            remoteAXTimeouts: (.milliseconds(500), .milliseconds(500)),
            voiceOverReadsHostTouch: voiceOverReadsHostTouch)
        connection.bindSession(
            SessionConnectionContext(selectedApplicationID: { Self.bundleID }, requireConfirmation: { _ in }))
        self.connection = connection
        self.generation = generation
        self.ax = ax
        ax.setHit { [overlay] point in
            if overlay.on.withLock({ $0 }), frames.banner.contains(point) { return 7 }
            if frames.pay.contains(point) { return 2 }
            if frames.email.contains(point) { return 4 }
            if frames.password.contains(point) { return 5 }
            if frames.far.contains(point) { return 8 }
            return nil
        }
    }

    /// Puts the banner over the button.
    func coverButton() { overlay.on.withLock { $0 = true } }

    func stop() async { _ = await connection.shutdown() }

    // MARK: Grounded elements

    func grounded(
        _ id: String, role: PerceptionRole, type: IOSAutomationElementType, label: String, identifier: String? = nil,
        value: String? = nil, frame: CGRect, activationPoint: CGPoint? = nil,
        enabled: Bool = true, focused: Bool? = nil, keyboardShown: Bool? = nil
    ) throws -> GroundedElement {
        GroundedElement(
            elementID: id,
            signature: ElementSignature(
                role: role, platformRole: "automation:\(type.rawValue)/role:0", accessibilityIdentifier: identifier,
                label: label, value: value,
                frameInScreenPoints: try ScreenRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)),
            activationPointInScreenPoints: try activationPoint.map { try ScreenPoint(x: $0.x, y: $0.y) },
            enabled: enabled, focused: focused, placeholder: nil, descendants: [], keyboardShown: keyboardShown)
    }

    func pay(enabled: Bool = true, frame: CGRect? = nil) throws -> GroundedElement {
        try grounded(
            "pay", role: .button, type: .button, label: "Pay", identifier: "pay", frame: frame ?? frames.pay,
            enabled: enabled)
    }

    func email(value: String? = nil, focused: Bool? = nil, keyboardShown: Bool? = nil) throws -> GroundedElement {
        try grounded(
            "email", role: .textField, type: .textField, label: "Email", identifier: "email", value: value,
            frame: frames.email, focused: focused, keyboardShown: keyboardShown)
    }

    func password() throws -> GroundedElement {
        try grounded(
            "password", role: .secureTextField, type: .secureTextField, label: "Password", identifier: "password",
            frame: frames.password, focused: false)
    }

    func far() throws -> GroundedElement {
        try grounded("far", role: .button, type: .button, label: "Far", identifier: "far", frame: frames.far)
    }

    // MARK: Requests

    static func request(
        _ action: PlatformElementInputAction, _ grounding: GroundedElement?, id: String = "action-1"
    ) -> PlatformInputActionRequest {
        PlatformInputActionRequest(actionID: id, action: .element(action), grounding: grounding)
    }

    static func target(_ identifier: String) throws -> ElementTarget {
        try ElementTarget(accessibilityIdentifier: identifier)
    }

    func perform(_ action: PlatformElementInputAction, _ grounding: GroundedElement?) async throws -> PlatformActionResult {
        try await connection.performInput(Self.request(action, grounding))
    }

    /// A point in points of the UI, normalized by its viewport.
    func normalized(_ point: CGPoint, in viewport: CGRect) throws -> NormalizedPoint {
        try NormalizedPoint(x: (point.x - viewport.minX) / viewport.width, y: (point.y - viewport.minY) / viewport.height)
    }

    static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    /// Whether a hit test was asked at `point`, give or take the float noise of a normalized round trip.
    func hitTested(near point: CGPoint) -> Bool {
        ax.hitPoints.contains { abs($0.x - point.x) < 1e-6 && abs($0.y - point.y) < 1e-6 }
    }
}

@Suite("Physical iOS device element input (X-10)", .timeLimit(.minutes(1)))
struct IOSDeviceElementInputTests {
    private static func reason(_ error: TrailError) -> String? { error.details.first { $0.key == "reason" }?.value }

    private func panel(_ x: Double, _ y: Double) throws -> IOSDevicePanelPoint {
        IOSDevicePanelPoint(normalized: try NormalizedPoint(x: x, y: y))
    }

    @Test("The Runtime grounds element input on this provider")
    func grounding() async throws {
        let rig = ElementInputRig()
        #expect(rig.connection.elementGrounding == .runtime)
        await rig.stop()
    }

    @Test("On iOS 26 with VoiceOver on, element input runs and the reader state says touches bypass the reader")
    func elementInputOnIOS26WithVoiceOverRunsAndMarksReceipt() async throws {
        let rig = ElementInputRig(voiceOver: true, voiceOverReadsHostTouch: false)
        let result = try await rig.perform(
            .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
        #expect(!rig.generation.touches.isEmpty)
        #expect(!result.touches.isEmpty)
        let state = try #require(try await rig.connection.screenReaderState())
        #expect(state.enabled)
        #expect(state.reader == .voiceOver)
        #expect(state.touchReachesReader == false)
        await rig.stop()
    }

    @Test("On iOS 27 with VoiceOver on, the reader state carries no touchReachesReader and a fill stays refused")
    func iOS27WithVoiceOverKeepsFillRefusal() async throws {
        let rig = ElementInputRig(voiceOver: true, voiceOverReadsHostTouch: true)
        let state = try #require(try await rig.connection.screenReaderState())
        #expect(state.enabled)
        #expect(state.touchReachesReader == nil)
        do {
            _ = try await rig.perform(
                .fill(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("email"), text: "x"),
                rig.email(value: "old"))
            Issue.record("a fill went through with VoiceOver on")
        } catch let error as TrailError {
            #expect(error.details.contains { $0.key == "reason" && $0.value == "screen_reader_active" })
        }
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("A tap lands at the centre of the frame, after a hit test there, and is reported upright")
    func tapPortrait() async throws {
        let rig = ElementInputRig()
        let result = try await rig.perform(
            .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
        let center = ElementInputRig.center(rig.frames.pay)
        let ui = try rig.normalized(center, in: rig.frames.root)
        let point = IOSDevicePanelPoint(normalized: ui)
        #expect(rig.generation.touches == [.init(phase: .down, point: point), .init(phase: .up, point: point)])
        #expect(rig.ax.hitPoints == [center])
        #expect(result.touches == [PerformedTouch.tap(at: ui)])
        #expect(result.resolution?.method == .liveResolvedPoint)
        #expect(result.resolution?.point == ui)
        await rig.stop()
    }

    @Test("A supplied activation point wins over the frame centre and is hit-tested before touch")
    func tapActivationPoint() async throws {
        let rig = ElementInputRig()
        let activation = CGPoint(x: rig.frames.pay.maxX - 8, y: rig.frames.pay.midY)
        let grounded = try rig.grounded(
            "pay", role: .button, type: .button, label: "Pay", identifier: "pay",
            frame: rig.frames.pay, activationPoint: activation)

        let result = try await rig.perform(
            .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), grounded)
        let ui = try rig.normalized(activation, in: rig.frames.root)
        let point = IOSDevicePanelPoint(normalized: ui)
        #expect(rig.generation.touches == [.init(phase: .down, point: point), .init(phase: .up, point: point)])
        #expect(rig.ax.hitPoints == [activation])
        #expect(result.touches == [PerformedTouch.tap(at: ui)])
        await rig.stop()
    }

    @Test("In landscape-left the UI point goes to the portrait panel as (1 - y, x), and the hit test is in UI points")
    func tapLandscapeLeft() async throws {
        let rig = ElementInputRig(landscape: true)
        let result = try await rig.perform(
            .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
        let center = ElementInputRig.center(rig.frames.pay)
        let ui = try rig.normalized(center, in: rig.frames.root)
        let expected = try panel(1 - ui.y, ui.x)
        #expect(rig.generation.touches == [.init(phase: .down, point: expected), .init(phase: .up, point: expected)])
        #expect(rig.ax.hitPoints == [center])
        // The overlay of the mirror draws the UI's own upright space.
        #expect(result.touches == [PerformedTouch.tap(at: ui)])
        await rig.stop()
    }

    @Test("VoiceOver gesture contacts are in the UI's space: landscape-left turns them to the portrait panel too (B24)")
    func voiceOverContactsLandscapeLeft() async throws {
        let rig = ElementInputRig(landscape: true)
        // `screen-reader next` flicks left to right across the UI; the panel is portrait, so on its side that is
        // a move along the panel's y axis, or VoiceOver sees a vertical swipe (it scrolled, the focus stayed).
        let start = IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.2, 0.5))
        let end = IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.8, 0.5))
        try await rig.connection.sendTouchContacts([start])
        try await rig.connection.sendTouchContacts([end])
        // One finger: the plain touch. The panel is 0...65535 per axis: a round trip through the normalized point may
        // land one unit off.
        let sent = rig.generation.touches
        #expect(sent.map(\.phase) == [.down, .move])
        let expected = [(0.5, 0.2), (0.5, 0.8)].map { (Double(UInt16.max) * $0.0, Double(UInt16.max) * $0.1) }
        for (touch, want) in zip(sent, expected) {
            #expect(abs(Double(touch.point.x) - want.0) <= 1.5 && abs(Double(touch.point.y) - want.1) <= 1.5, "\(touch)")
        }
        #expect(rig.generation.multitouchFrames.isEmpty)
        await rig.stop()
    }

    @Test("A VoiceOver down the device refuses as a stale contact is released and sent again (B33)")
    func voiceOverStaleContactIsReleased() async throws {
        let rig = ElementInputRig()
        rig.generation.failTouch(at: 0, with: .rejected("invalid HID state transition: touch contact is already down"))
        let down = IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.5, 0.5))
        let up = IOSDeviceTouchContact(id: 2, touching: false, point: try panel(0.5, 0.5))
        try await rig.connection.sendTouchContacts([down])
        try await rig.connection.sendTouchContacts([up])
        #expect(rig.generation.touches.map(\.phase) == [.down, .cancel, .down, .up])
        await rig.stop()
    }

    @Test("A VoiceOver frame that fails releases the contact it may have left down, and the next gesture starts clean (B33)")
    func voiceOverFailedFrameReleasesContact() async throws {
        let rig = ElementInputRig()
        let down = IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.5, 0.5))
        let move = IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.6, 0.5))
        try await rig.connection.sendTouchContacts([down])
        rig.generation.failTouch(at: 1, with: .other("transient"))
        await #expect(throws: TrailError.self) { try await rig.connection.sendTouchContacts([move]) }
        // The failed move is followed by a cancel; the next gesture begins with a fresh down.
        #expect(rig.generation.touches.map(\.phase) == [.down, .move, .cancel])
        try await rig.connection.sendTouchContacts([down])
        #expect(rig.generation.touches.map(\.phase) == [.down, .move, .cancel, .down])
        await rig.stop()
    }

    @Test("A failed multi-finger VoiceOver frame lifts its fingers (B33)")
    func voiceOverFailedMultiFingerFrameLifts() async throws {
        let rig = ElementInputRig()
        let fingers = [
            IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.4, 0.5)),
            IOSDeviceTouchContact(id: 3, touching: true, point: try panel(0.6, 0.5)),
        ]
        rig.generation.failMultiTouch(at: 0, with: .other("transient"))
        await #expect(throws: TrailError.self) { try await rig.connection.sendTouchContacts(fingers) }
        let frames = rig.generation.multitouchFrames
        #expect(frames.count == 2)
        #expect(frames.last?.allSatisfy { !$0.touching } == true)
        await rig.stop()
    }

    @Test("A failed VoiceOver lift releases the contact it leaves down (B33)")
    func voiceOverFailedLiftReleasesContact() async throws {
        let rig = ElementInputRig()
        let down = IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.5, 0.5))
        let up = IOSDeviceTouchContact(id: 2, touching: false, point: try panel(0.5, 0.5))
        try await rig.connection.sendTouchContacts([down])
        rig.generation.failTouch(at: 1, with: .other("transient"))
        await #expect(throws: TrailError.self) { try await rig.connection.sendTouchContacts([up]) }
        #expect(rig.generation.touches.map(\.phase) == [.down, .up, .cancel])
        await rig.stop()
    }

    @Test("A stale multi-finger contact is released and the gesture sent again (B33)")
    func voiceOverStaleMultiFingerContact() async throws {
        let rig = ElementInputRig()
        let fingers = [
            IOSDeviceTouchContact(id: 2, touching: true, point: try panel(0.4, 0.5)),
            IOSDeviceTouchContact(id: 3, touching: true, point: try panel(0.6, 0.5)),
        ]
        rig.generation.failMultiTouch(at: 0, with: .rejected("invalid HID state transition: touch contact is already down"))
        try await rig.connection.sendTouchContacts(fingers)
        let frames = rig.generation.multitouchFrames
        #expect(frames.count == 3)
        #expect(frames[1].allSatisfy { !$0.touching })
        #expect(frames[2].allSatisfy { $0.touching })
        await rig.stop()
    }

    @Test("A portrait-only app with the device on its side is the identity")
    func tapPortraitOnlyAppOnItsSide() async throws {
        let rig = ElementInputRig()
        rig.generation.currentOrientation = IOSDeviceOrientationState(
            orientation: .landscapeLeft, nonFlatOrientation: .landscapeLeft, locked: false)
        _ = try await rig.perform(
            .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
        let ui = try rig.normalized(ElementInputRig.center(rig.frames.pay), in: rig.frames.root)
        let point = IOSDevicePanelPoint(normalized: ui)
        #expect(rig.generation.touches == [.init(phase: .down, point: point), .init(phase: .up, point: point)])
        await rig.stop()
    }

    @Test("With VoiceOver on, an element tap goes to the reader as a finger at the element")
    func voiceOverOnTapReachesReader() async throws {
        let rig = ElementInputRig(voiceOver: true)
        _ = try await rig.perform(
            .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
        let ui = try rig.normalized(ElementInputRig.center(rig.frames.pay), in: rig.frames.root)
        let point = IOSDevicePanelPoint(normalized: ui)
        #expect(rig.generation.touches == [.init(phase: .down, point: point), .init(phase: .up, point: point)])
        await rig.stop()
    }

    @Test("With VoiceOver on, a fill is refused screen_reader_active before anything is touched")
    func voiceOverOnFillRefused() async throws {
        let rig = ElementInputRig(voiceOver: true)
        do {
            _ = try await rig.perform(
                .fill(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("email"), text: "x"),
                rig.email(value: "old"))
            Issue.record("a fill went through with VoiceOver on")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
            #expect(error.details.contains { $0.key == "reason" && $0.value == "screen_reader_active" })
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.ax.hitPoints.isEmpty)
        await rig.stop()
    }

    @Test("A covered target is refused with no touch")
    func covered() async throws {
        let rig = ElementInputRig()
        rig.coverButton()
        do {
            _ = try await rig.perform(
                .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
            Issue.record("the tap went through a banner")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
            #expect(Self.reason(error) == "target_covered")
            #expect(error.details.first { $0.key == "cause" }?.value == "Banner")
            #expect(error.details.first { $0.key == "elementId" }?.value == "pay")
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.generation.digitizers.isEmpty)
        await rig.stop()
    }

    @Test("A disabled target is refused with no hit test and no touch")
    func disabled() async throws {
        let rig = ElementInputRig()
        do {
            _ = try await rig.perform(
                .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")),
                try rig.pay(enabled: false))
            Issue.record("a disabled element was tapped")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
            #expect(Self.reason(error) == "target_not_hittable")
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.ax.hitPoints.isEmpty)
        await rig.stop()
    }

    @Test("A target off screen is refused offscreen, saying where, with no touch")
    func offscreen() async throws {
        let rig = ElementInputRig()
        do {
            _ = try await rig.perform(
                .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("far")), try rig.far())
            Issue.record("an off-screen element was tapped")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
            #expect(Self.reason(error) == "target_not_hittable")
            #expect(error.details.contains { $0.key == "y" })
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.ax.hitPoints.isEmpty)
        await rig.stop()
    }

    @Test("A grounding is required: an ungrounded element action is an internal error")
    func ungrounded() async throws {
        let rig = ElementInputRig()
        do {
            _ = try await rig.perform(
                .tap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), nil)
            Issue.record("an ungrounded element action ran")
        } catch let error as TrailError {
            #expect(error.code == .internal)
        }
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("A double tap is two taps at the element's point")
    func doubleTap() async throws {
        let rig = ElementInputRig()
        let result = try await rig.perform(
            .doubleTap(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay")), try rig.pay())
        #expect(rig.generation.touches.map(\.phase) == [.down, .up, .down, .up])
        #expect(Set(rig.generation.touches.map(\.point)).count == 1)
        #expect(result.touches.map(\.kind) == [.doubleTap])
        await rig.stop()
    }

    @Test("A long press holds at the element's point, then lifts")
    func longPress() async throws {
        let rig = ElementInputRig()
        let result = try await rig.perform(
            .longPress(
                applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay"),
                duration: try InputDuration(milliseconds: 800)),
            try rig.pay())
        #expect(rig.generation.touches.map(\.phase) == [.down, .up])
        #expect(result.touches.map(\.kind) == [.longPress])
        #expect(result.touches.first?.durationMilliseconds == 800)
        await rig.stop()
    }

    // MARK: Type

    enum Handoff: CaseIterable {
        case oldFocus, delayed, afterDelete, lastInstant, ignored, recycled
    }

    private struct Keyboard {
        var values = ["email": "old", "password": "keep"]
        var events: [String] = []
        var reads = 0
        var diverted = false

        func receiver(_ handoff: Handoff) -> String {
            switch handoff {
            case .oldFocus: "password"
            case .delayed: reads < 3 ? "password" : "email"
            case .afterDelete: events.isEmpty ? "email" : "password"
            case .lastInstant: diverted ? "password" : "email"
            case .ignored, .recycled: "email"
            }
        }

        mutating func receive(_ usage: UInt16, handoff: Handoff) throws {
            // The receiver can change inside the transport after the last accessibility read.
            let field = handoff == .lastInstant ? "password" : receiver(handoff)
            if usage == 0x2A {
                events.append("-" + field)
                _ = values[field]?.popLast()
            } else {
                events.append("+" + field)
                values[field]?.append("x")
            }
        }
    }

    @Test("Directed input never changes the other buffer, even when the target eventually gets the text",
          arguments: Handoff.allCases)
    func recipients(_ handoff: Handoff) async throws {
        let rig = ElementInputRig()
        let keyboard = Mutex(Keyboard())
        let generation = rig.generation
        for (id, name, rect) in [(UInt64(4), "email", rig.frames.email), (5, "password", rig.frames.password)] {
            var field = FakeRemoteAXService.Element(
                identifier: name, frame: (rect.minX, rect.minY, rect.width, rect.height),
                automationType: Int64(IOSAutomationElementType.textField.rawValue))
            field.valueProvider = { keyboard.withLock { $0.values[name] ?? "" } }
            field.traitsProvider = { [weak generation] in
                keyboard.withLock {
                    if id == 4 && generation?.touches.isEmpty == false { $0.reads += 1 }
                    return $0.receiver(handoff) == name ? 1 << 21 : 0
                }
            }
            field.setValue = { value in
                keyboard.withLock { state in
                    // Replacement targets the named object even if focus moves inside the setter.
                    if handoff == .lastInstant { state.diverted = true }
                    if handoff == .ignored { return true }
                    state.events.append("-" + name)
                    state.values[name] = ""
                    if handoff == .afterDelete { return false }
                    state.events.append("+" + name)
                    state.values[name] = value
                    return true
                }
            }
            if handoff == .recycled {
                // The old object still answers the hit test. Only a different object with
                // its identifier survives in the tree that answers after the tap.
                field.identifier = "email"
                field.traitsProvider = { 1 << 21 }
                rig.ax.update(1) { $0.children = [2, 5] }
            }
            rig.ax.add(id, field)
        }
        rig.generation.receiveKey.withLock { callback in
            callback = { usage in try keyboard.withLock { try $0.receive(usage, handoff: handoff) } }
        }
        var failure: TrailError?
        do {
            _ = try await rig.perform(
                .fill(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("email"), text: "x"),
                rig.email(value: "old"))
        } catch let error as TrailError {
            failure = error
        }
        let final = keyboard.withLock { $0 }
        #expect(final.values["password"] == "keep")
        #expect(!final.events.contains { $0.hasSuffix("password") })
        #expect(rig.ax.requestTypes.filter { $0 == 8 }.count == (handoff == .oldFocus || handoff == .recycled ? 0 : 1))
        #expect(rig.generation.edges.isEmpty)
        switch handoff {
        case .oldFocus, .recycled:
            #expect(final.events.isEmpty)
            #expect(final.values["email"] == "old")
            #expect(failure?.code == .targetNotActionable)
        case .afterDelete:
            #expect(final.events == ["-email"])
            #expect(final.values["email"] == "")
            #expect(failure?.code == .actionOutcomeUnknown)
        case .lastInstant:
            #expect(final.events == ["-email", "+email"])
            #expect(final.values["email"] == "x")
            #expect(failure?.code == .actionOutcomeUnknown)
        case .ignored:
            #expect(final.events.isEmpty)
            #expect(final.values["email"] == "old")
            #expect(failure?.code == .actionOutcomeUnknown)
        case .delayed:
            #expect(final.values["email"] == "x")
            #expect(final.events == ["-email", "+email"])
            #expect(failure == nil)
        }
        await rig.stop()
    }

    private struct CancelledReply: RemoteAXRequesting {
        let service: any RemoteAXRequesting

        func request(_ request: AXPTranslatorRequest) async throws -> AXPTranslatorResponse {
            let result = try await service.request(request)
            if request.type == .setAttribute { throw CancellationError() }
            return result
        }
    }

    @Test("Cancellation after the first effect cannot repeat the edit or move it to a second field")
    func cancelledWrite() async throws {
        let rig = ElementInputRig(fieldStartsFocused: true)
        let keyboard = Mutex(Keyboard())
        for (id, name) in [(UInt64(4), "email"), (5, "password")] {
            rig.ax.update(id) { field in
                field.setValue = { _ in
                    keyboard.withLock {
                        $0.events.append("-" + name)
                        $0.values[name] = ""
                    }
                    return true
                }
            }
        }
        let editor = try IOSFieldEditor(target: ElementInputRig.target("email"), grounding: rig.email())
        let tree = try await rig.connection.readApplicationTree(applicationID: ElementInputRig.bundleID)
        let node = try #require(IOSDeviceElementReading.focusedEditor(editor, in: tree))
        let (session, _) = try await rig.connection.requireReadableAccessibility()
        await #expect(throws: IOSFieldEditor.uncertain) {
            try await session.withReader { reader in
                let cancelling = IOSDeviceAccessibilityReader(requester: CancelledReply(service: reader.requester))
                try await cancelling.replaceValue("new", of: node, editor: editor)
            }
        }
        let final = keyboard.withLock { $0 }
        #expect(final.values == ["email": "", "password": "keep"])
        #expect(final.events == ["-email"])
        #expect(rig.ax.requestTypes.filter { $0 == 8 } == [8])
        await rig.stop()
    }

    @Test("Directed type cannot replace a selection with global keystrokes", arguments: [true, false])
    func insertion(focused: Bool) async throws {
        let rig = ElementInputRig(fieldStartsFocused: focused)
        await #expect(throws: IOSFieldEditor.unsupportedInsertion) {
            try await rig.perform(
                .type(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("email"), text: "ab"),
                rig.email(focused: focused, keyboardShown: focused))
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.generation.edges.isEmpty)
        await rig.stop()
    }

    @Test("Explicit typing into the current focus still sends keys")
    func currentFocus() async throws {
        let rig = ElementInputRig(fieldStartsFocused: true)
        _ = try await rig.connection.performInput(
            PlatformInputActionRequest(actionID: "focused", action: .physical(.typeFocused(text: "ab"))))
        #expect(rig.generation.edges.filter { $0.edge == .down }.map(\.usage) == [4, 5])
        await rig.stop()
    }

    @Test("A read-only editor refuses before clearing or sending any keys")
    func readOnly() async throws {
        let rig = ElementInputRig()
        await #expect(throws: IOSFieldEditor.unsupported) {
            try await rig.perform(
                .fill(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("email"), text: "new"),
                rig.email(value: "old"))
        }
        #expect(rig.generation.edges.isEmpty)
        #expect(!rig.ax.requestTypes.contains(8))
        await rig.stop()
    }

    @Test("A clear sends one empty value to the editor and no keyboard events")
    func fillEmptyText() async throws {
        let rig = ElementInputRig()
        let buffer = Mutex("old")
        rig.ax.update(4) { field in
            field.valueProvider = { buffer.withLock { $0 } }
            field.setValue = { text in
                buffer.withLock { $0 = text }
                return true
            }
        }
        _ = try await rig.perform(
            .fill(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("email"), text: ""),
            rig.email(value: "old"))
        #expect(buffer.withLock { $0 } == "")
        #expect(rig.ax.requestTypes.filter { $0 == 8 } == [8])
        #expect(rig.generation.edges.isEmpty)
        await rig.stop()
    }

    @Test("A secure field refuses an unreadable replacement without disclosing text")
    func secureRefusal() async throws {
        let rig = ElementInputRig()
        rig.ax.update(5) {
            $0.automationType = Int64(IOSAutomationElementType.textField.rawValue)
            $0.traits = 1 << 24
        }
        await #expect(throws: IOSFieldEditor.unsupported) {
            try await rig.perform(
                .fill(applicationID: ElementInputRig.bundleID, target: ElementInputRig.target("password"), text: "private"),
                rig.password())
        }
        #expect(rig.generation.edges.isEmpty)
        #expect(rig.generation.touches.isEmpty)
        #expect(!rig.ax.requestTypes.contains(8))
        await rig.stop()
    }

    @Test("Secure roles and secure traits both suppress field values", arguments: [true, false])
    func secureNodeNeverEchoes(traitOnly: Bool) throws {
        let node = IOSDeviceAXNode(
            object: AXPTranslationObject(pid: 1, objectID: 5, isApplicationElement: false), parentIndex: nil, depth: 0,
            label: "Password", value: "hunter2", placeholder: "", valueDescription: "", identifier: "password",
            frame: CGRect(x: 0, y: 0, width: 100, height: 40),
            automationType: (traitOnly ? IOSAutomationElementType.textField : .secureTextField).rawValue,
            role: 0, traits: traitOnly ? 1 << 24 : 0, isElement: true,
            isEnabled: true, isSelected: false, isFocused: true, isVisible: true, isRemote: false, remotePID: 0,
            childCount: 0)
        #expect(IOSDeviceAccessibilityPerceptionMapper.role(of: node) == .secureTextField)
        #expect(IOSDeviceElementReading.signature(of: node)?.value == nil)
        let candidate = IOSDeviceElementReading.candidate(of: node)
        #expect(candidate.value == nil)
        #expect(candidate.secure)
        #expect(IOSAccessibilityFill.isTextEntry(candidate))
    }

    @Test("Fill of something that is not a text field is refused")
    func fillNotAField() async throws {
        let rig = ElementInputRig()
        do {
            _ = try await rig.perform(
                .fill(applicationID: ElementInputRig.bundleID, target: try ElementInputRig.target("pay"), text: "x"),
                try rig.pay())
            Issue.record("a button was filled")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
        }
        #expect(rig.generation.touches.isEmpty)
        #expect(rig.generation.edges.isEmpty)
        await rig.stop()
    }
}
