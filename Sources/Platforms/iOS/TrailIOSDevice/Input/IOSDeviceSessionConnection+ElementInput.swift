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
/// 4. a fill writes the focused accessibility object directly. Hardware keys have no destination.
///
/// The remote service has no proven selected-text setter for insertion at the caret.
/// Not done: the native action (type 7) as an alternative for a covered target.
///
/// With VoiceOver on (iOS 27, where the host's touch reaches the reader), a touch goes to the reader as a
/// person's finger (`ScreenReaderTouch`): a tap moves its cursor to the element, and the Runtime touches the
/// element before a double tap so the reader activates this one. A fill through the reader is not proven,
/// so it is refused `screen_reader_active` before anything is touched. Verifying the filled value is the
/// Runtime's.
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
        if case .fill = action, voiceOverReadsHostTouch, await voiceOverIsOn() {
            throw TrailError(
                code: .inputUnsupported,
                message: "VoiceOver is on: filling a field through it is not supported. Turn VoiceOver off "
                    + "(trail screen-reader off), or drive it with trail screen-reader.",
                details: base + [.init(key: "reason", value: "screen_reader_active")]
            )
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
        case .type:
            throw IOSFieldEditor.unsupportedInsertion
        case let .fill(applicationID, target, text):
            let editor = try IOSFieldEditor(target: target, grounding: grounding)
            guard editor.role != .secureTextField else { throw IOSFieldEditor.unsupported }
            let queryPoint = hitTestPoint(forUIPoint: uiPoint, in: space)
            guard let hit = try await hitTestOccupant(atUIPoint: queryPoint),
                  editor.matches(IOSDeviceElementReading.candidate(of: hit), traits: hit.traits)
            else { throw IOSFieldEditor.unidentified }
            try Task.checkCancellation()
            try await touch({ .tap(point: $0) }, at: point, in: space, actionID: actionID, log: &log)
            try await replaceValue(text, editor: editor, object: hit.object, applicationID: applicationID)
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

    private func replaceValue(
        _ text: String, editor: IOSFieldEditor, object: AXPTranslationObject, applicationID: String
    ) async throws {
        let started = clock.now()
        while true {
            try Task.checkCancellation()
            let walk = try await readApplicationTree(applicationID: applicationID)
            if let node = IOSDeviceElementReading.focusedEditor(editor, in: walk) {
                guard node.object == object else { throw IOSFieldEditor.unidentified }
                let (session, _) = try await requireReadableAccessibility()
                try await session.withReader { reader in
                    try await reader.replaceValue(text, of: node, editor: editor)
                }
                return
            }
            guard clock.now() &- started < IOSAccessibilityTextFocus.deadlineNanoseconds else {
                throw IOSFieldEditor.unidentified
            }
            try await sleepInput(IOSAccessibilityTextFocus.pollNanoseconds)
        }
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

extension IOSDeviceAccessibilityReader {
    /// A read may reconnect. Once the setter starts, contain every transport failure so
    /// the session can never replay the write on a new connection.
    func replaceValue(_ text: String, of node: IOSDeviceAXNode, editor: IOSFieldEditor) async throws {
        let object = node.object
        let writable = try await requester.request(.init(
            type: .canSetAttribute, attribute: AXPAttribute.value.rawValue, object: object))
        guard writable.requestType == AXPRequestType.canSetAttribute.rawValue,
              writable.error == 0, writable.result.boolValue == true,
              writable.object == nil || writable.object == object else { throw IOSFieldEditor.unsupported }
        guard let current = try await self.node(object, parentIndex: nil, depth: 0)?.node,
              current.isVisible, current.isFocused || IOSAccessibilityTextFocus.isEditing(current.traits),
              editor.matches(IOSDeviceElementReading.candidate(of: current), traits: current.traits)
        else { throw IOSFieldEditor.unidentified }

        try Task.checkCancellation()
        do {
            let reply = try await requester.request(.init(
                type: .setAttribute, attribute: AXPAttribute.value.rawValue, object: object,
                parameters: .dictionary([.init(key: .string("value"), value: .string(text))])))
            guard reply.requestType == AXPRequestType.setAttribute.rawValue,
                  reply.error == 0, reply.object == nil || reply.object == object,
                  reply.result.boolValue != false,
                  let after = try await self.node(object, parentIndex: nil, depth: 0)?.node,
                  after.isVisible, after.isFocused || IOSAccessibilityTextFocus.isEditing(after.traits),
                  editor.matches(IOSDeviceElementReading.candidate(of: after), traits: after.traits)
            else { throw IOSFieldEditor.uncertain }
            if editor.role != .secureTextField, after.value == current.value, after.value != text {
                throw IOSFieldEditor.uncertain
            }
            try Task.checkCancellation()
        } catch {
            throw IOSFieldEditor.uncertain
        }
    }
}
