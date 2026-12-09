import CoreGraphics
import Foundation
import TrailIOSAccessibility
import TrailLogging
import TrailRuntime

/// Element-scoped input of a physical iPhone, the simulator's contract on the phone's tree: the Runtime
/// grounds the query in the Perception snapshot (`elementGrounding = .runtime`) and this acts on the element it
/// hands over, never resolving the query again. Ported from `IOSSimulatorSessionConnection`'s accessibility path:
///
/// 1. the element's point (the centre of its frame: see `elementPoint`), refused `offscreen` when it is not on screen;
/// 2. a hit test at that point, refusing `covered` when something else is on top (the tree has no `isHittable`);
/// 3. an ordinary HID touch there, converted from the UI's space to the portrait panel's, every touch
///    reported as a `PerformedTouch` in the UI's upright space like the point-scoped path;
/// 4. `type` taps the field first (unless it already holds focus), waits for focus and types through Indigo;
///    `fill` puts the caret at the real end, deletes what the field holds reading it back, then types.
///
/// Not done: the native action (type 7) as an alternative for a covered target, and
/// translating taps into VoiceOver gestures: with VoiceOver on, a touch only moves the reader's cursor
/// (measured on the iPhone, iOS 27.3: Back tapped, nothing changed), so element input is refused
/// `screen_reader_active` before anything is touched. Verifying the filled value is the Runtime's.
extension IOSDeviceSessionConnection {
    func performElementInput(
        _ action: PlatformElementInputAction,
        request: PlatformInputActionRequest
    ) async throws -> PlatformActionResult {
        guard let grounding = request.grounding else {
            // The Runtime grounds every element action for this provider; an ungrounded one would have to be
            // resolved again here, on a read nobody showed the caller.
            throw TrailError(
                code: .internal,
                message: "iOS element input arrived without the element the Runtime grounded.",
                details: [.init(key: "actionId", value: request.actionID)]
            )
        }
        let actionID = request.actionID
        let resolutionStarted = clock.now()
        let base: [TrailErrorDetail] = [
            .init(key: "actionId", value: actionID),
            .init(key: "elementId", value: grounding.elementID),
        ]
        guard grounding.enabled else {
            throw TapHitTest.notHittableError(
                cause: "disabled",
                message: "The element is disabled, so there is nothing to activate.",
                elementID: grounding.elementID,
                actionID: actionID
            )
        }
        // On iOS 26 a host touch bypasses VoiceOver and reaches the app, so there is nothing to refuse: the receipt's
        // screen reader state carries the notice (`touchReachesReader == false`).
        if voiceOverReadsHostTouch, await voiceOverIsOn() {
            throw TrailError(
                code: .inputUnsupported,
                message: "VoiceOver is on: a touch only moves its cursor and activates nothing. Turn VoiceOver off "
                    + "(trail screen-reader off), or drive it with trail screen-reader.",
                details: base + [.init(key: "reason", value: "screen_reader_active")]
            )
        }
        // Text the keyboard cannot type is refused before anything is touched.
        let typed: String? = switch action {
        case let .type(_, _, text): text
        case let .fill(_, _, text): text
        default: nil
        }
        if let typed, case let .failure(untypeable) = IOSDeviceKeyMap.strokes(for: typed) {
            throw Self.untypeableError(untypeable.character)
        }
        guard let space = try await elementSpace(applicationID: action.applicationID) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The orientation of the app's screen could not be read, so nothing was tapped. Ask again.",
                retryable: true,
                details: base + [.init(key: "reason", value: "ui_orientation_unknown")]
            )
        }
        let geometry = try space.geometry()
        guard let point = Self.elementPoint(of: grounding, in: geometry),
            let uiPoint = Self.elementUIPoint(of: grounding)
        else {
            throw Self.offscreen(grounding, geometry: geometry, base: base)
        }
        try await requireUncovered(grounding, at: uiPoint, in: space, actionID: actionID)
        let resolution = InputResolution(
            method: .liveResolvedPoint,
            target: action.target,
            point: point,
            frameInScreenPoints: grounding.signature.frameInScreenPoints,
            geometry: geometry
        )
        let resolutionNanoseconds = clock.now() &- resolutionStarted

        let dispatchStarted = clock.now()
        var log = PerformedTouchLog(startedAtNanoseconds: dispatchStarted)
        switch action {
        case .tap:
            try await touch({ .tap(point: $0) }, at: point, in: space, actionID: actionID, log: &log)
        case .doubleTap:
            try await touch({ .doubleTap(point: $0) }, at: point, in: space, actionID: actionID, log: &log)
        case let .longPress(_, _, duration):
            try await touch({ .longPress(point: $0, duration: duration) }, at: point, in: space, actionID: actionID, log: &log)
        case let .type(applicationID, _, text):
            try await typeIntoField(
                text, into: grounding, at: point, in: space, applicationID: applicationID, actionID: actionID, log: &log
            )
        case let .fill(applicationID, target, text):
            try await fill(
                text, into: grounding, target: target, at: point, in: space, applicationID: applicationID,
                actionID: actionID, log: &log
            )
        }
        return PlatformActionResult(
            resolution: resolution,
            resolutionNanoseconds: resolutionNanoseconds,
            dispatchNanoseconds: clock.now() &- dispatchStarted,
            touches: log.touches
        )
    }

    // MARK: Refusals

    private static func offscreen(
        _ grounding: GroundedElement, geometry: ScreenGeometry, base: [TrailErrorDetail]
    ) -> TrailError {
        guard let position = elementPosition(of: grounding, in: geometry) else {
            return TapHitTest.notHittableError(
                cause: grounding.signature.frameInScreenPoints.isEmpty ? "zero_size" : "no_activation_point",
                message: "The element exposes no point to tap, so there is nowhere honest to tap.",
                elementID: grounding.elementID,
                actionID: base.first { $0.key == "actionId" }?.value
            )
        }
        // The point lies outside the screen (or the frame does not meet it): the element is partly or wholly off screen.
        return TapHitTest.notHittableError(
            cause: "offscreen",
            message: String(
                format: "The element's activation point is off screen (x=%.3f, y=%.3f); scroll it into view and ask again.",
                position.x, position.y
            ),
            elementID: grounding.elementID,
            actionID: base.first { $0.key == "actionId" }?.value,
            extra: [
                .init(key: "x", value: String(format: "%.3f", position.x)),
                .init(key: "y", value: String(format: "%.3f", position.y)),
            ]
        )
    }

    /// The tree has no `isHittable`: a button under the tab bar reports a valid frame, and without this the tap lands
    /// on the tab bar while the caller is told it succeeded. A hit test that fails is a refusal, never a tap in the
    /// dark; a point where nothing accessible answers does not refute the target (a drawn control).
    private static let hitTestLogger = TrailLogger(.ios, "device-hit-test")

    private func requireUncovered(
        _ grounding: GroundedElement, at point: CGPoint, in space: IOSDeviceElementSpace, actionID: String
    ) async throws {
        let coverage: TapHitTest.Verdict
        do {
            coverage = try await hitTestVerdict(of: grounding, atUIPoint: point, in: space)
        } catch let error as TrailError {
            // Already says what to do (device locked, service unresponsive, session closed).
            throw error
        } catch {
            if error is CancellationError { throw error }
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The element's point could not be hit-tested, so nothing was tapped. Ask again.",
                retryable: true,
                details: [
                    .init(key: "actionId", value: actionID),
                    .init(key: "reason", value: "hit_test_failed"),
                    .init(key: "cause", value: String(describing: type(of: error))),
                ]
            )
        }
        switch coverage {
        case .clear:
            return
        case let .unrelatedOccupant(frame):
            Self.hitTestLogger.debug(
                "hit-test answered an element that does not hold the touch point; tapping anyway",
                ["actionId": .id(actionID), "frame": .private(String(describing: frame))]
            )
        case let .moved(current):
            throw TapHitTest.movedError(
                from: grounding.signature.frameInScreenPoints, to: current,
                elementID: grounding.elementID, actionID: actionID
            )
        case let .covered(cover):
            throw TapHitTest.coveredError(cause: cover, elementID: grounding.elementID, actionID: actionID)
        }
    }

    // MARK: Touch

    /// One finger gesture at `point` (normalized in the UI's space): sent at the panel point, reported at the UI's.
    private func touch(
        _ make: (NormalizedPoint) -> PhysicalInputAction,
        at point: NormalizedPoint,
        in space: IOSDeviceElementSpace,
        actionID: String,
        log: inout PerformedTouchLog
    ) async throws {
        let panel = try space.panelPoint(fromUI: point)
        let started = clock.now()
        // Already the panel's point: straight to the digitizer, not through the screen-space conversion.
        try await sendPanelTouches(make(panel), context: [.init(key: "actionId", value: actionID)])
        if let touch = PerformedTouch(make(point)) { log.add([touch], stepStartedAtNanoseconds: started) }
    }

    private func press(_ key: InputKey, actionID: String) async throws {
        _ = try await performInput(PlatformInputActionRequest(actionID: actionID, action: .physical(.pressKey(key))))
    }

    private func typeFocused(_ text: String, actionID: String) async throws {
        _ = try await performInput(PlatformInputActionRequest(actionID: actionID, action: .physical(.typeFocused(text: text))))
    }

    // MARK: Type

    private func typeIntoField(
        _ text: String,
        into grounding: GroundedElement,
        at point: NormalizedPoint,
        in space: IOSDeviceElementSpace,
        applicationID: String,
        actionID: String,
        log: inout PerformedTouchLog
    ) async throws {
        let candidate = IOSDeviceElementReading.candidate(of: grounding)
        // The snapshot the field was grounded in already says whether the keyboard is up; the tree is read again
        // only when it shows none or a limit cut it. An editing field is focus too (no keyboard with VoiceOver).
        var keyboardShown = grounding.keyboardShown == true
        if !keyboardShown {
            do {
                keyboardShown = IOSDeviceElementReading.focusEvident(in: try await readApplicationTree(applicationID: applicationID))
            } catch {
                Self.logger.debug(
                    "physical device keyboard read before typing failed; tapping the field first",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        // A field that already has focus is not tapped again: the tap would open the edit menu and eat the first key.
        if IOSAccessibilityTextFocus.needsTap(candidate, keyboardShown: keyboardShown) {
            try await touch({ .tap(point: $0) }, at: point, in: space, actionID: actionID, log: &log)
            try await awaitTextFocus(requiredFor: candidate, applicationID: applicationID, actionID: actionID)
        }
        try await typeFocused(text, actionID: actionID)
    }

    /// Waits for the tap to give a text field keyboard focus. Nothing has been typed yet, so a field that never takes
    /// focus is a refusal the caller can retry, not an unknown outcome. A target that is not itself a text field (a
    /// wrapper that forwards focus) keeps going after the wait: keys go to whatever has focus.
    private func awaitTextFocus(
        requiredFor target: IOSAccessibilityCandidate, applicationID: String, actionID: String
    ) async throws {
        let started = clock.now()
        while true {
            do {
                if IOSDeviceElementReading.textFocusHolder(in: try await readApplicationTree(applicationID: applicationID)) {
                    return
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                Self.logger.debug(
                    "physical device focus read-back failed; retrying",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
            if clock.now() &- started >= IOSAccessibilityTextFocus.deadlineNanoseconds { break }
            try await sleepInput(IOSAccessibilityTextFocus.pollNanoseconds)
        }
        guard IOSAccessibilityFill.isTextEntry(target) else {
            Self.logger.debug("physical device: no text field reported focus after the tap; the target is not one, typing anyway")
            return
        }
        throw TrailError(
            code: .targetNotActionable,
            message: """
            The field was tapped but did not take keyboard focus within \
            \(IOSAccessibilityTextFocus.deadlineNanoseconds / 1_000_000_000) s, so nothing was typed. \
            Check that it is enabled and not covered, then ask again.
            """,
            details: [
                .init(key: "actionId", value: actionID),
                .init(key: "reason", value: "focus_not_acquired"),
            ]
        )
    }

    // MARK: Fill

    /// `fill`: caret to the real end, delete what the field holds, read it back and delete again (at most twice
    /// more), then type. The Runtime verifies the final value; this only has to leave the field empty before typing,
    /// or not type at all.
    private func fill(
        _ text: String,
        into grounding: GroundedElement,
        target: ElementTarget,
        at point: NormalizedPoint,
        in space: IOSDeviceElementSpace,
        applicationID: String,
        actionID: String,
        log: inout PerformedTouchLog
    ) async throws {
        let candidate = IOSDeviceElementReading.candidate(of: grounding)
        guard IOSAccessibilityFill.isTextEntry(candidate) else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The matched element is not a text field, so there is no value to fill.",
                details: [.init(key: "actionId", value: actionID)]
            )
        }
        let geometry = try space.geometry()
        var caret = point
        for candidatePoint in IOSAccessibilityFill.caretPoints(for: candidate, activationPoint: point, geometry: geometry) {
            // The first point that lands on the field itself (a clear button may sit in the corner).
            do {
                if let occupant = try await hitTestOccupant(atUIPoint: space.points(of: candidatePoint)),
                    let signature = IOSDeviceElementReading.signature(of: occupant),
                    GroundedElement.sameIdentity(grounding.signature, signature)
                {
                    caret = candidatePoint
                    break
                }
            } catch {
                if error is CancellationError { throw error }
                Self.logger.debug(
                    "physical device fill caret hit test failed; trying the next point",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        // The caret tap is the fill's only touch: the deletes and the text are keys. It always taps (the caret goes
        // to the end), then waits for the focus keys reach.
        try await touch({ .tap(point: $0) }, at: caret, in: space, actionID: actionID, log: &log)
        try await awaitTextFocus(requiredFor: candidate, applicationID: applicationID, actionID: actionID)
        // From here the field may already have changed: whatever fails is an unknown outcome, never a refusal the
        // caller could safely retry.
        do {
            var field = candidate
            var pass = 0
            while true {
                let deletes = IOSAccessibilityFill.deleteCount(for: field, firstPass: pass == 0)
                if deletes == 0 { break }
                for _ in 0 ..< deletes { try await press(.deleteBackward, actionID: actionID) }
                // A secure field cannot be read back; its single pass is all there is.
                if field.secure { break }
                let leftover = try await locateField(target, near: candidate, applicationID: applicationID, geometry: geometry)
                guard pass < IOSAccessibilityFill.maximumExtraPasses else {
                    if let leftover, IOSAccessibilityFill.deleteCount(for: leftover, firstPass: false) > 0 {
                        // Typing now would append to what is left. Leave the field as it is; the Runtime's
                        // read-back reports the leftover.
                        Self.logger.debug(
                            "physical device fill could not empty the field; not typing",
                            ["device": .id(udid), "passes": .public(pass + 1)]
                        )
                        return
                    }
                    break
                }
                pass += 1
                guard let leftover else {
                    Self.logger.debug("physical device fill read-back lost the field between passes; typing into the focused field")
                    break
                }
                field = leftover
            }
            if !text.isEmpty { try await typeFocused(text, actionID: actionID) }
        } catch {
            throw Self.unknownOutcome(error)
        }
    }

    private func locateField(
        _ target: ElementTarget,
        near candidate: IOSAccessibilityCandidate,
        applicationID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilityCandidate? {
        let walk = try await readApplicationTree(applicationID: applicationID)
        return IOSAccessibilityFill.locate(
            target,
            near: candidate.frameInScreenPoints,
            in: IOSDeviceElementReading.surface(of: walk, geometry: geometry)
        )
    }

    private static func unknownOutcome(_ error: any Error) -> TrailError {
        if let trailError = error as? TrailError, trailError.code == .actionOutcomeUnknown { return trailError }
        return TrailError(
            code: .actionOutcomeUnknown,
            message: "The fill began, but its end could not be proven.",
            details: [.init(key: "cause", value: (error as? TrailError)?.code.rawValue ?? "internal")]
        )
    }

    /// Whether VoiceOver is on now, from the connection's observation (one read on first use, then only when the
    /// device pushes a toggle: no configuration read per action). A state that cannot be read is logged by the
    /// observation and taken as off: the refusal is a courtesy over an outcome the settle would report as unchanged
    /// anyway.
    func voiceOverIsOn() async -> Bool {
        guard let enabled = await IOSDeviceVoiceOverObservation.attached(to: self).current() else {
            Self.logger.debug("VoiceOver state unknown before element input; going ahead", ["device": .id(udid)])
            return false
        }
        return enabled
    }
}
