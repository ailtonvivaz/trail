import Foundation
import TrailLogging
import TrailRuntime

/// Input of a physical iPhone: the single finger of the universal HID service, and the hardware
/// buttons and keyboard of Indigo, over the generation's tunnel. No media session is involved, so input
/// works with no mirror open and the microphone stays free.
///
/// Like the other physical providers, touch reaches the lock screen too (the user's PIN is entered through
/// the mirror; Trail never unlocks the device), so nothing here is gated on `deviceLockState`.
///
/// Supported: the point-scoped gestures (tap, double tap, long press, swipe, drag), the mirror's live
/// pointer, Home, App Switcher (Home pressed twice), the hardware buttons (volume, side
/// button, Action), typing (U.S./ABC hardware layout, accents by Option dead keys) and the named keys.
/// A contact that begins on a screen edge (the mirror's pointer or a swipe/drag from 0 or 1) goes through
/// Indigo's digitizer marked with that edge, so it makes the system edge gesture (Home, App Switcher,
/// Notification and Control Center), with no mirror open too.
/// Element input uses the grounded accessibility object (`+ElementInput.swift`). Only explicit typing into
/// the current focus uses hardware keys. Back and shake answer `input_unsupported`.
///
/// Every send reports one of three results, which `touchError` maps: delivered; not delivered (the tunnel is
/// gone, or the device refused it locally: retryable, nothing happened); outcome unknown (no
/// acknowledgement in time, or a gesture cut off after some of its phases went out: not retryable, a blind
/// retry could repeat the action).
extension IOSDeviceSessionConnection: InputConnection {
    /// How long a tap keeps the finger down (the idevice crate's own tap hold).
    static let tapHoldNanoseconds: UInt64 = 50_000_000
    /// One swipe/drag step, close to a 60 Hz finger.
    static let moveStepNanoseconds: UInt64 = 16_000_000
    static let doubleTapGapNanoseconds: UInt64 = 100_000_000
    /// Between the two Home presses of the App Switcher (a double press, as the Simulator sends it).
    static let homeDoublePressGapNanoseconds: UInt64 = 120_000_000
    /// How long Home is held for a press.
    static let buttonHoldNanoseconds: UInt64 = 80_000_000
    /// Between the edges of one key, and between keys (DeviceControl's 30 ms).
    static let keyIntervalNanoseconds: UInt64 = 30_000_000

    /// Element input is grounded by the Runtime in the Perception snapshot, which on the phone is the remote
    /// accessibility tree the tap acts on (`IOSDeviceSessionConnection+ElementInput.swift`).
    public var elementGrounding: ElementGrounding { .runtime }

    public func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try Task.checkCancellation()
        try admitInput()
        defer { activity.fire() }
        guard case let .physical(action) = request.action else {
            guard case let .element(elementAction) = request.action else {
                throw Self.unsupported(capability: "elementInput")
            }
            return try await performElementInput(elementAction, request: request)
        }
        let started = clock.now()
        let context: [TrailErrorDetail] = [.init(key: "actionId", value: request.actionID)]
        if case let .multiTouch(gesture) = action {
            let touches = try await performMultiTouch(gesture, context: context)
            return PlatformActionResult(
                resolution: nil,
                resolutionNanoseconds: 0,
                dispatchNanoseconds: clock.now() &- started,
                touches: touches
            )
        }
        switch action {
        case .home, .appSwitcher, .pressButton, .typeFocused, .pressKey:
            var edges = IOSDeviceEdgeSender(connection: self, context: context)
            try await run(action, with: &edges)
        default:
            // The point is in the screen geometry's space (the interface's): to the portrait panel, once.
            try await sendPanelTouches(Self.mapPoints(action, panelPoint(fromScreen:)), context: context)
        }
        return PlatformActionResult(
            resolution: nil,
            resolutionNanoseconds: 0,
            dispatchNanoseconds: clock.now() &- started,
            touches: PerformedTouch(action).map { [$0] } ?? []
        )
    }

    public func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try Task.checkCancellation()
        try admitInput()
        defer { if event.phase == .ended { activity.fire() } }
        // Fingers are per contact: a gesture that began with one finger stays on the single-finger path
        // while it is alone, and moves to report 0x09 once a second finger is down (the first finger is
        // lifted on the single path and goes down again in the report, see `handOverSingleContact`). A
        // gesture on 0x09 stays there until it ends, even back down to one finger.
        let onMultiFinger = multiFingerContact.withLock { $0?.gestureID == event.gestureID }
        if onMultiFinger || event.fingerCount > 1 {
            if !onMultiFinger { try await handOverSingleContact(event) }
            try await performMultiFingerPointer(event)
            return
        }
        let point = IOSDevicePanelPoint(normalized: panelPoint(fromScreen: event.point))
        let edge = pointerContact.withLock { contact -> IOSDeviceScreenEdge in
            if event.phase == .began {
                // The edge is the panel's (where the system gesture starts), not the turned interface's.
                let edge = IOSDeviceScreenEdge(ScreenEdges(startingAt: panelPoint(fromScreen: event.point)))
                contact = (event.gestureID, edge, point)
                return edge
            }
            guard let current = contact, current.gestureID == event.gestureID else { return .none }
            if event.isFinal { contact = nil } else { contact = (current.gestureID, current.edge, point) }
            return current.edge
        }
        do {
            if edge != .none {
                let phase: IOSDeviceDigitizerPhase = switch event.phase {
                case .began: .start
                case .moved: .move
                case .ended, .cancelled: .end
                }
                try await generation.digitizer(phase: phase, point: point, edge: edge)
                return
            }
            let phase: IOSDeviceTouchPhase = switch event.phase {
            case .began: .down
            case .moved: .move
            case .ended: .up
            case .cancelled: .cancel
            }
            try await generation.touch(phase: phase, point: point)
        } catch let failure as IOSDeviceInputFailure {
            if event.phase == .cancelled, edge == .none, case .rejected = failure {
                // No finger was down (the gesture never began, or an earlier phase already released it).
                Self.logger.debug(
                    "physical device pointer cancel with no finger down",
                    ["device": .id(udid), "gesture": .id(event.gestureID), "detail": .private(failure.message)]
                )
                return
            }
            throw touchError(
                failure,
                delivered: 0,
                context: [
                    .init(key: "gestureId", value: event.gestureID),
                    .init(key: "sequence", value: String(event.sequence)),
                    .init(key: "phase", value: event.phase.rawValue),
                ]
            )
        }
    }

    /// A touch gesture whose points are already the portrait panel's (the element tap converted them itself).
    func sendPanelTouches(_ action: PhysicalInputAction, context: [TrailErrorDetail]) async throws {
        var sender = IOSDeviceTouchSender(connection: self, context: context)
        try await run(action, with: &sender)
    }

    /// `action` with every point it carries passed through `convert`; actions without a point are returned as is.
    static func mapPoints(
        _ action: PhysicalInputAction, _ convert: (NormalizedPoint) -> NormalizedPoint
    ) -> PhysicalInputAction {
        switch action {
        case let .tap(point): .tap(point: convert(point))
        case let .doubleTap(point): .doubleTap(point: convert(point))
        case let .longPress(point, duration): .longPress(point: convert(point), duration: duration)
        case let .swipe(from, to, duration): .swipe(from: convert(from), to: convert(to), duration: duration)
        case let .drag(from, to, hold, move):
            .drag(from: convert(from), to: convert(to), holdDuration: hold, moveDuration: move)
        default: action
        }
    }

    // MARK: Gestures

    private func run(_ action: PhysicalInputAction, with sender: inout IOSDeviceTouchSender) async throws {
        do {
            switch action {
            case let .tap(point):
                try await tap(at: point, with: &sender)
            case let .doubleTap(point):
                try await tap(at: point, with: &sender)
                try await sleep(Self.doubleTapGapNanoseconds)
                try await tap(at: point, with: &sender)
            case let .longPress(point, duration):
                try await sender.send(.down, point)
                try await sleep(duration.milliseconds * 1_000_000)
                try await sender.send(.up, point)
            case let .swipe(from, to, duration):
                try await sender.send(.down, from)
                try await move(from: from, to: to, nanoseconds: duration.milliseconds * 1_000_000, with: &sender)
                try await sender.send(.up, to)
            case let .drag(from, to, holdDuration, moveDuration):
                try await sender.send(.down, from)
                try await sleep(holdDuration.milliseconds * 1_000_000)
                try await move(from: from, to: to, nanoseconds: moveDuration.milliseconds * 1_000_000, with: &sender)
                try await sender.send(.up, to)
            case .typeFocused, .pressKey, .home, .appSwitcher, .pressButton:
                throw TrailError(code: .internal, message: "A button or key action reached the touch path.")
            case .multiTouch:
                throw TrailError(code: .internal, message: "A multi-finger action reached the single-finger path.")
            case .back:
                throw Self.unsupported(capability: "systemNavigation")
            case .shake:
                throw Self.unsupported(capability: "shake")
            }
        } catch {
            // A gesture cut off with the finger down (cancelled, or a phase failed) releases it, best effort.
            await sender.releaseIfDown(after: error)
            throw error
        }
    }

    /// A gesture that began on the single-finger path and gains a second finger: lifts the first finger
    /// there (at its last point; with an edge mark the Indigo digitizer `end`), so the 0x09 report that
    /// follows can put every finger down. The two paths keep separate contact state on the device, so the
    /// first finger cannot be carried across; it lifts and goes down again in the same frame.
    private func handOverSingleContact(_ event: InteractivePointerEvent) async throws {
        guard let single = pointerContact.withLock({ contact -> (edge: IOSDeviceScreenEdge, point: IOSDevicePanelPoint)? in
            guard let current = contact, current.gestureID == event.gestureID else { return nil }
            contact = nil
            return (current.edge, current.point)
        }) else { return }
        do {
            if single.edge != .none {
                try await generation.digitizer(phase: .end, point: single.point, edge: single.edge)
            } else {
                try await generation.touch(phase: .up, point: single.point)
            }
            // A lift and a landing at the same point back to back: the simulator's guest kept the first
            // touch down for good; the 0x09 report waits for the lift to settle.
            try await Task.sleep(for: .milliseconds(50))
        } catch {
            Self.logger.debug(
                "physical device single-finger release before multi-finger hand-over failed",
                [
                    "device": .id(udid), "gesture": .id(event.gestureID),
                    "error.type": .type(of: error), "error": .error(error),
                ]
            )
            throw touchError(
                error,
                delivered: 0,
                context: [
                    .init(key: "gestureId", value: event.gestureID),
                    .init(key: "sequence", value: String(event.sequence)),
                    .init(key: "phase", value: event.phase.rawValue),
                ]
            )
        }
    }

    /// The mirror's live per-finger gesture on report 0x09: every frame is one report of the fingers in it,
    /// each finger with a contact id of its own for as long as it is down (`DigitizerContactIdentifiers`: a
    /// lifted finger's id reused at once left that finger down in the guest), each finger with its own touch
    /// state (a finger that lifts is reported untouched once and is absent from the next frame). No edge
    /// gesture: a system edge swipe is one finger.
    private func performMultiFingerPointer(_ event: InteractivePointerEvent) async throws {
        let context: [TrailErrorDetail] = [
            .init(key: "gestureId", value: event.gestureID),
            .init(key: "sequence", value: String(event.sequence)),
            .init(key: "phase", value: event.phase.rawValue),
        ]
        let now = ContinuousClock.now
        let contacts = contactIdentifiers.withLock { identifiers in
            event.contacts.map { contact in
                let touching = contact.phase == .began || contact.phase == .moved
                return IOSDeviceTouchContact(
                    id: identifiers.identifier(finger: contact.id, touching: touching, at: now),
                    touching: touching,
                    point: IOSDevicePanelPoint(normalized: panelPoint(fromScreen: contact.point))
                )
            }
        }
        let stillDown = contacts.filter(\.touching)
        let refusal: TrailError? = multiFingerContact.withLock { active in
            // The first frame of a gesture (or the one that hands a single finger over) has no entry yet;
            // the daemon already checked the order of the frames.
            if let current = active, current.gestureID != event.gestureID {
                return TrailError(
                    code: .claimConflict,
                    message: "An interactive pointer gesture is already active."
                )
            }
            return nil
        }
        if let refusal { throw refusal }
        do {
            try await generation.sendTouchContacts(contacts)
        } catch {
            Self.logger.debug(
                "physical device multi-finger pointer phase failed",
                [
                    "device": .id(udid), "gesture": .id(event.gestureID), "fingers": .public(event.fingerCount),
                    "phase": .public(event.phase), "error.type": .type(of: error), "error": .error(error),
                ]
            )
            // A failed final frame still ends the gesture: keeping it would refuse every next touch.
            if event.isFinal { multiFingerContact.withLock { $0 = nil } }
            throw touchError(error, delivered: 0, context: context)
        }
        multiFingerContact.withLock { $0 = stillDown.isEmpty ? nil : (event.gestureID, stillDown) }
    }

    /// Lifts the fingers of a live multi-finger gesture still down (teardown); best-effort, logged.
    func liftLiveMultiFingerContacts() async {
        guard let active = multiFingerContact.withLock({ contact -> (gestureID: String, contacts: [IOSDeviceTouchContact])? in
            defer { contact = nil }
            return contact
        }) else { return }
        let lifted = active.contacts.map { IOSDeviceTouchContact(id: $0.id, touching: false, point: $0.point) }
        contactIdentifiers.withLock { $0.releaseAll(at: .now) }
        do {
            try await generation.sendTouchContacts(lifted)
        } catch {
            Self.logger.debug(
                "physical device multi-finger pointer release failed",
                ["device": .id(udid), "gesture": .id(active.gestureID), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    /// Several fingers at once through the universal HID service's multi-contact report (one report per frame,
    /// 1...5 contacts, MT0). The plan is resolved upright; each finger goes to the portrait panel once, like a
    /// single touch. Contact ids are small and stable per finger (`index + 1`); the fingers are always lifted
    /// by `MultiTouchPlan.play`, even when a report fails or the gesture is cancelled.
    private func performMultiTouch(
        _ gesture: MultiTouchGesture,
        context: [TrailErrorDetail]
    ) async throws -> [PerformedTouch] {
        let viewport = try await screenGeometry().viewportInScreenPoints
        guard viewport.width > 0, viewport.height > 0 else {
            throw notReady("The screen has no size to place the fingers on.", reason: "screen_geometry_unavailable")
        }
        let plan = try gesture.plan(screenAspectRatio: viewport.width / viewport.height)
        var delivered = 0
        do {
            try await plan.play(
                sleepMilliseconds: { try await sleep($0 &* 1_000_000) },
                send: { points, phase in
                    let contacts = points.enumerated().map { index, point in
                        IOSDeviceTouchContact(
                            id: UInt8(index + 1),
                            touching: phase != .up,
                            point: IOSDevicePanelPoint(normalized: panelPoint(fromScreen: point))
                        )
                    }
                    try await generation.sendTouchContacts(contacts)
                    delivered += 1
                }
            )
        } catch {
            Self.logger.debug(
                "physical device multi-finger gesture failed",
                [
                    "device": .id(udid), "fingers": .public(plan.fingerCount), "delivered": .public(delivered),
                    "error.type": .type(of: error), "error": .error(error),
                ]
            )
            throw touchError(error, delivered: delivered, context: context)
        }
        return gesture.performedTouches(plan)
    }

    /// Home, buttons, typing and keys: Indigo edges.
    private func run(_ action: PhysicalInputAction, with sender: inout IOSDeviceEdgeSender) async throws {
        do {
            switch action {
            case .home:
                try await sender.press(.button(.home), holding: Self.buttonHoldNanoseconds)
            case .appSwitcher:
                // Home pressed twice, as on an iPhone with a Home button; the Simulator sends the same
                // to an iPhone without one. Deterministic, unlike the held edge swipe (which works through
                // the digitizer, but depends on how far and how long the finger holds).
                try await sender.press(.button(.home), holding: Self.buttonHoldNanoseconds)
                try await sleep(Self.homeDoublePressGapNanoseconds)
                try await sender.press(.button(.home), holding: Self.buttonHoldNanoseconds)
            case let .pressButton(button, hold):
                guard let usage = IOSDeviceButtonUsage(button) else {
                    throw Self.unsupported(capability: "hardwareButton.\(button.rawValue)")
                }
                try await sender.press(.button(usage), holding: max(hold.milliseconds * 1_000_000, Self.buttonHoldNanoseconds))
            case let .pressKey(key, modifiers):
                let stroke = IOSDeviceKeyMap.stroke(for: key, modifiers: modifiers)
                for modifier in stroke.modifiers { try await sender.send(.key(modifier), .down) }
                try await sender.press(.key(stroke.usage), holding: Self.keyIntervalNanoseconds)
                for modifier in stroke.modifiers.reversed() { try await sender.send(.key(modifier), .up) }
            case let .typeFocused(text):
                let strokes: [IOSDeviceKeyMap.Stroke]
                switch IOSDeviceKeyMap.strokes(for: text) {
                case let .success(all): strokes = all
                case let .failure(untypeable):
                    throw Self.untypeableError(untypeable.character)
                }
                for stroke in strokes {
                    for modifier in stroke.modifiers { try await sender.send(.key(modifier), .down) }
                    try await sender.press(.key(stroke.usage), holding: Self.keyIntervalNanoseconds)
                    for modifier in stroke.modifiers.reversed() { try await sender.send(.key(modifier), .up) }
                    try await sleep(Self.keyIntervalNanoseconds)
                }
            default:
                throw TrailError(code: .internal, message: "A touch action reached the button and key path.")
            }
        } catch {
            await sender.releaseHeld()
            throw error
        }
    }

    public func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        try Task.checkCancellation()
        try admitInput()
        guard let usage = IOSDeviceButtonUsage(button) else {
            throw Self.unsupported(capability: "hardwareButton.\(button.rawValue)")
        }
        var sender = IOSDeviceEdgeSender(connection: self, context: [.init(key: "button", value: button.rawValue)])
        try await sender.send(.button(usage), phase == .down ? .down : .up)
    }

    func sleepInput(_ nanoseconds: UInt64) async throws { try await sleep(nanoseconds) }

    private func tap(at point: NormalizedPoint, with sender: inout IOSDeviceTouchSender) async throws {
        try await sender.send(.down, point)
        try await sleep(Self.tapHoldNanoseconds)
        try await sender.send(.up, point)
    }

    private func move(
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: UInt64,
        with sender: inout IOSDeviceTouchSender
    ) async throws {
        let steps = max(1, Int(nanoseconds / Self.moveStepNanoseconds))
        let stepNanoseconds = nanoseconds / UInt64(steps)
        for step in 1 ... steps {
            try await sleep(stepNanoseconds)
            let progress = Double(step) / Double(steps)
            let point = try NormalizedPoint(
                x: from.x + (to.x - from.x) * progress,
                y: from.y + (to.y - from.y) * progress
            )
            try await sender.send(.move, point)
        }
    }

    private func sleep(_ nanoseconds: UInt64) async throws {
        guard nanoseconds > 0 else { return }
        let (deadline, overflow) = clock.now().addingReportingOverflow(nanoseconds)
        try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
    }

    // MARK: Errors

    func admitInput() throws {
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
    }

    /// The refusal of a character the hardware keyboard layout cannot type.
    static func untypeableError(_ character: Character) -> TrailError {
        TrailError(
            code: .inputUnsupported,
            message: "The physical iPhone's keyboard cannot type \"\(character)\": only the U.S. layout's characters and accented Latin letters can be typed.",
            details: [.init(key: "reason", value: "character_untypeable")]
        )
    }

    static func unsupported(capability: String) -> TrailError {
        TrailError(
            code: .inputUnsupported,
            message: "This input is not available on a physical iPhone.",
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                .init(key: "capability", value: capability),
            ]
        )
    }

    /// The Trail error of a failed send. `delivered` counts the phases of this action already acknowledged:
    /// with any, the action is half done and its outcome unknown whatever the cause.
    func touchError(_ error: any Error, delivered: Int, context: [TrailErrorDetail]) -> TrailError {
        if let trail = error as? TrailError { return trail }
        guard let failure = error as? IOSDeviceInputFailure else {
            Self.logger.debug(
                "physical device touch failed with an unexpected error",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return TrailError(code: .internal, message: "The touch could not be sent to the physical device.", details: context)
        }
        Self.logger.debug(
            "physical device touch not completed",
            ["device": .id(udid), "delivered": .public(delivered), "detail": .private(failure.message)]
        )
        return IOSDeviceFailureContainment.inputError(
            failure, delivered: delivered, deviceID: deviceID, context: context
        )
    }
}

/// The phases of one gesture on its way to the device: counts what was acknowledged, so a failure is told as
/// "nothing happened" or "outcome unknown", and knows whether the finger is still down. A contact that begins on
/// a screen edge (`ScreenEdges`, the Simulator's rule) goes through Indigo's digitizer marked with that edge, so a
/// swipe from the bottom or the top makes the system gesture; any other through the touchscreen.
struct IOSDeviceTouchSender {
    let connection: IOSDeviceSessionConnection
    let context: [TrailErrorDetail]
    private(set) var delivered = 0
    private var fingerDown = false
    private var lastPoint: IOSDevicePanelPoint?
    private var edge: IOSDeviceScreenEdge = .none

    init(connection: IOSDeviceSessionConnection, context: [TrailErrorDetail]) {
        self.connection = connection
        self.context = context
    }

    mutating func send(_ phase: IOSDeviceTouchPhase, _ point: NormalizedPoint) async throws {
        let panel = IOSDevicePanelPoint(normalized: point)
        if phase == .down { edge = IOSDeviceScreenEdge(ScreenEdges(startingAt: point)) }
        do {
            try await attempt(phase, panel)
        } catch {
            throw connection.touchError(error, delivered: delivered, context: context)
        }
        delivered += 1
        lastPoint = panel
        fingerDown = phase == .down || phase == .move
    }

    /// A `down` the device refuses locally (a stale contact from a gesture that never lifted) is released
    /// with a cancel and sent once more: nothing reached the device by the refused send.
    private func attempt(_ phase: IOSDeviceTouchPhase, _ panel: IOSDevicePanelPoint) async throws {
        if edge != .none {
            try await connection.generation.digitizer(phase: Self.digitizerPhase(phase), point: panel, edge: edge)
            return
        }
        do {
            try await connection.generation.touch(phase: phase, point: panel)
        } catch IOSDeviceInputFailure.rejected(let message) where phase == .down && delivered == 0 {
            IOSDeviceSessionConnection.logger.debug(
                "physical device touch down refused; releasing a stale contact",
                ["device": .id(connection.udid), "detail": .private(message)]
            )
            try? await connection.generation.touch(phase: .cancel, point: panel)
            try await connection.generation.touch(phase: phase, point: panel)
        }
    }

    private static func digitizerPhase(_ phase: IOSDeviceTouchPhase) -> IOSDeviceDigitizerPhase {
        switch phase {
        case .down: .start
        case .move: .move
        case .up, .cancel: .end
        }
    }

    /// Lifts a finger left down by a gesture that ended with `error`. The finger of a cut tunnel is the
    /// device's to drop; a failed cancel is only logged.
    func releaseIfDown(after error: any Error) async {
        guard fingerDown, let lastPoint else { return }
        do {
            if edge != .none {
                try await connection.generation.digitizer(phase: .end, point: lastPoint, edge: edge)
            } else {
                try await connection.generation.touch(phase: .cancel, point: lastPoint)
            }
        } catch {
            IOSDeviceSessionConnection.logger.debug(
                "physical device touch release after a cut gesture failed",
                ["device": .id(connection.udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }
}

/// The Indigo edges of one action: counts what was acknowledged (like `IOSDeviceTouchSender`) and releases,
/// best effort, whatever a cut action left down.
struct IOSDeviceEdgeSender {
    enum Control: Hashable {
        case button(IOSDeviceButtonUsage)
        case key(UInt16)
    }

    let connection: IOSDeviceSessionConnection
    let context: [TrailErrorDetail]
    private(set) var delivered = 0
    private var held: [Control] = []

    init(connection: IOSDeviceSessionConnection, context: [TrailErrorDetail]) {
        self.connection = connection
        self.context = context
    }

    mutating func send(_ control: Control, _ edge: IOSDeviceInputEdge) async throws {
        do {
            try await Self.dispatch(control, edge, through: connection.generation)
        } catch {
            throw connection.touchError(error, delivered: delivered, context: context)
        }
        delivered += 1
        if edge == .down {
            held.append(control)
        } else {
            held.removeAll { $0 == control }
        }
    }

    mutating func press(_ control: Control, holding nanoseconds: UInt64) async throws {
        try await send(control, .down)
        try await connection.sleepInput(nanoseconds)
        try await send(control, .up)
    }

    func releaseHeld() async {
        for control in held.reversed() {
            do {
                try await Self.dispatch(control, .cancel, through: connection.generation)
            } catch {
                IOSDeviceSessionConnection.logger.debug(
                    "physical device input release after a cut action failed",
                    ["device": .id(connection.udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
    }

    private static func dispatch(_ control: Control, _ edge: IOSDeviceInputEdge, through generation: any IOSDeviceGeneration) async throws {
        switch control {
        case let .button(usage): try await generation.button(usage, edge: edge)
        case let .key(usage): try await generation.key(usage: usage, edge: edge)
        }
    }
}
