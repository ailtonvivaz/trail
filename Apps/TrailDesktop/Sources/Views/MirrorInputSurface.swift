import SwiftUI
import TrailMedia
import TrailMirror

/// Turns a view into the device's input surface: pointer gestures, inspector hover/selection and
/// keyboard text, all routed by `MirrorInteractionPolicy`. The 2D mirror and the 3D fold mirror
/// share it and differ only in how a view point maps to the device's upright normalized point.
struct MirrorInputSurface: ViewModifier {
    private static let tapDistanceThreshold: CGFloat = 0.01

    @Bindable var workspace: DeviceWorkspaceController
    /// The device point under a view point, or nil where the view shows no device screen.
    let devicePoint: (CGPoint) -> CGPoint?
    /// The touch drawn under the pointer (`MirrorTouchView`, or the 3D screen).
    @Binding var touch: TouchTrail
    /// Where a drag that starts off the device screen and its frame goes (the 3D mirror turns
    /// the model); nil ignores it. One on the frame waits to swipe in from the edge.
    var backgroundDrag: MirrorBackgroundDrag?
    /// The touch ring's shape on screen under a view point (`MirrorTouchPointer`): a circle of
    /// diameter 1 to view points, a scale on the flat 2D mirror, the screen's projection there in
    /// 3D. Over the device screen the pointer is that ring; nil keeps the system pointer.
    var touchPointerShape: ((CGPoint) -> CGAffineTransform?)?
    /// Where an upright normalized device point shows in this view (nil where hidden). With it the
    /// surface takes multi-finger input (⌥, ⌥ + 2…5, trackpad pinch, ⌥ + wheel); nil leaves it off.
    var viewPoint: ((CGPoint) -> CGPoint?)?
    /// The device screen's own width / height, upright (`MirrorMultiTouchGeometry.screenAspect`).
    var screenAspect: (() -> Double?)?

    /// Whether this surface is the mirror that takes input (`mirrorTakesInput`): a hidden 2D one under
    /// the 3D mirror never answers the multi-finger layer's window-wide events.
    @Environment(\.mirrorTakesInput) private var takesInput
    @State private var multiTouch = MirrorMultiTouchFingers()
    @State private var pointerActive = false
    /// The pointer hovers the device screen, where it shows as the touch ring.
    @State private var pointerOverScreen = false
    /// The ring's shape where the pointer last was on the screen.
    @State private var pointerShape: CGAffineTransform?
    @State private var gestureSuppressed = false
    @State private var pointerStart: CGPoint?
    @State private var gestureMaximumDistance: CGFloat = 0
    @State private var gestureRoute: MirrorInteractionRoute?
    @State private var backgroundDragging = false
    /// A drag that began on the screen's frame, waiting to cross into the screen: its last view
    /// point off the screen.
    @State private var entryWait: CGPoint?
    @State private var textPump = ScreenTextPump()
    @State private var quickNav = ScreenReaderQuickNav()
    @FocusState private var mirrorFocused: Bool

    func body(content: Content) -> some View {
        content
            .modifier(multiTouchModifier)
            .contentShape(Rectangle())
            .focusable()
            // The mirror takes keyboard focus to forward keys to the device; the screen itself
            // is the affordance, so the system focus ring would only frame the stream.
            .focusEffectDisabled()
            .focused($mirrorFocused)
            .onKeyPress(phases: .all, action: handleKeyPress)
            // The releases of the keys held now go to whoever takes the keyboard.
            .onChange(of: mirrorFocused) { _, _ in quickNav.reset() }
            // Turned on from the menu, the arrows must reach the mirror without a click on it first.
            .onChange(of: workspace.screenReader.isQuickNavOn) { _, isOn in
                if isOn, interactionPolicy.route(.type) == .device { mirrorFocused = true }
            }
            .gesture(inputGesture)
            .pointerStyle(touchPointerStyle)
            .onContinuousHover { phase in
                switch phase {
                case let .active(location):
                    pointerOverScreen = devicePoint(location) != nil
                    pointerShape = pointerOverScreen ? touchPointerShape?(location) : nil
                    routeInspectionHover(
                        at: devicePoint(location),
                        route: interactionPolicy.route(.hover)
                    )
                case .ended:
                    pointerOverScreen = false
                    clearInspectionHover()
                }
            }
            .onChange(of: interactionPolicy) { _, policy in
                interactionPolicyChanged(to: policy)
            }
            .onChange(of: workspace.touchBlock != nil) { _, blocked in
                guard blocked else { return }
                if pointerActive || entryWait != nil { suppressGestureUntilPointerUp() }
                multiTouch.cancel()
                touch.clear()
                entryWait = nil
            }
            .onChange(of: workspace.refusesInput) { _, controlled in
                guard controlled else { return }
                mirrorFocused = false
                textPump.cancel()
            }
            .onChange(of: textInputOwnership) { _, _ in
                mirrorFocused = false
                textPump.cancel()
            }
            .task(id: textInputOwnership) {
                await maintainTextInputOwnership(textInputOwnership)
            }
            .onDisappear {
                mirrorFocused = false
                textPump.cancel()
                if pointerActive {
                    workspace.pointerCancelled()
                    pointerActive = false
                }
                multiTouch.cancel()
                touch.clear()
                gestureSuppressed = false
                pointerStart = nil
                gestureMaximumDistance = 0
                gestureRoute = nil
                entryWait = nil
                if backgroundDragging {
                    backgroundDragging = false
                    backgroundDrag?.ended()
                }
                clearInspectionHover()
            }
    }

    private var inputGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if backgroundDragging {
                    backgroundDrag?.changed(value.translation)
                    return
                }
                guard !gestureSuppressed else { return }
                if gestureRoute == nil, entryWait == nil, devicePoint(value.startLocation) == nil {
                    if approachesScreen(value.startLocation) {
                        // Off the screen but on its frame: a swipe in from the edge (app
                        // switcher, split, Control Center). It neither turns the model nor
                        // touches until it crosses into the screen.
                        entryWait = value.startLocation
                    } else if let backgroundDrag, backgroundDrag.began() {
                        backgroundDragging = true
                        backgroundDrag.changed(value.translation)
                        return
                    } else {
                        gestureSuppressed = true
                        return
                    }
                }
                if let outside = entryWait {
                    guard let entry = screenEntry(from: outside, to: value.location) else {
                        entryWait = value.location
                        return
                    }
                    entryWait = nil
                    // The touch starts where the drag crossed the screen's edge, not at the
                    // first event inside: a fast drag lands well past the edge, and the guest
                    // recognizes an edge swipe only from a touch that begins on it.
                    guard beginGesture(at: entry) else { return }
                } else if gestureRoute == nil {
                    guard let point = devicePoint(value.location) else {
                        suppressGestureUntilPointerUp()
                        return
                    }
                    beginGesture(at: point)
                    return
                }
                guard let point = devicePoint(value.location) else {
                    // A host drag that leaves the device screen must not synthesize a second
                    // touch if it later re-enters before mouse-up.
                    suppressGestureUntilPointerUp()
                    return
                }

                recordGestureDistance(to: point)
                guard let activeRoute = gestureRoute else { return }
                switch activeRoute {
                case .device where pointerActive:
                    workspace.pointerMoved(to: point)
                    touch.moved(to: point, time: MirrorTouchClock.now)
                    // Hover is quiet while the button is down: the drag keeps the ring's shape.
                    if let shape = touchPointerShape?(value.location) { pointerShape = shape }
                case .accessibilityInspector, .perceptionInspector:
                    routeInspectionHover(at: point, route: activeRoute)
                default:
                    break
                }
            }
            .onEnded { value in
                if backgroundDragging {
                    backgroundDragging = false
                    backgroundDrag?.ended()
                    return
                }
                defer {
                    entryWait = nil
                    pointerActive = false
                    gestureSuppressed = false
                    pointerStart = nil
                    gestureMaximumDistance = 0
                    gestureRoute = nil
                }
                guard !gestureSuppressed else { return }
                guard let point = devicePoint(value.location) else {
                    if pointerActive {
                        workspace.pointerCancelled()
                        touch.clear()
                    }
                    return
                }

                recordGestureDistance(to: point)
                guard let activeRoute = gestureRoute else { return }
                switch activeRoute {
                case .device where pointerActive:
                    workspace.pointerEnded(at: point)
                    touch.ended(at: point, time: MirrorTouchClock.now)
                case .accessibilityInspector, .perceptionInspector:
                    if gestureMaximumDistance < Self.tapDistanceThreshold {
                        routeInspectionSelection(at: point, route: activeRoute)
                    }
                default:
                    break
                }
            }
    }

    private var multiTouchModifier: MirrorMultiTouchModifier {
        MirrorMultiTouchModifier(
            fingers: multiTouch,
            geometry: MirrorMultiTouchGeometry(
                devicePoint: devicePoint,
                viewPoint: viewPoint ?? { _ in nil },
                ringShape: touchPointerShape,
                screenAspect: screenAspect ?? { nil }
            ),
            sink: MirrorMultiTouchSink(
                isActive: { [takesInput] in takesInput },
                canTouch: { [workspace] in
                    viewPoint != nil
                        && interactionPolicy.route(.pointerBegan) == .device
                        && workspace.mirrorTakesTouches
                        && !workspace.refusesInput
                },
                began: { [workspace] in workspace.pointerBegan(at: $0) },
                moved: { [workspace] in workspace.pointerMoved(to: $0) },
                ended: { [workspace] in workspace.pointerEnded(at: $0) },
                cancelled: { [workspace] in workspace.pointerCancelled() }
            )
        )
    }

    private var interactionPolicy: MirrorInteractionPolicy {
        MirrorInteractionPolicy(
            accessibilityInspecting: accessibilityInspectionActive,
            perceptionInspecting: perceptionInspectionActive
        )
    }

    private var textInputOwnership: TextInputOwnership {
        TextInputOwnership(
            workspaceID: ObjectIdentifier(workspace),
            deviceID: workspace.device.id,
            route: interactionPolicy.route(.type)
        )
    }

    private var accessibilityInspectionActive: Bool {
        if case .idle = workspace.accessibility.elements.presentationState {
            return false
        }
        return true
    }

    private var perceptionInspectionActive: Bool {
        if case .idle = workspace.perception.presentationState {
            return false
        }
        return true
    }

    /// How near the device screen, in view points, a drag counts as starting on its frame.
    private static let frameReach: CGFloat = 24

    /// Starts the gesture at a device point: an inspector hover, or a device touch. False when
    /// nothing took it (the gesture is then suppressed until the pointer goes up).
    @discardableResult
    private func beginGesture(at point: CGPoint) -> Bool {
        pointerStart = point
        gestureMaximumDistance = 0
        let inspectorRoute = interactionPolicy.route(.hover)
        if inspectorRoute.isInspector {
            mirrorFocused = false
            gestureRoute = inspectorRoute
            routeInspectionHover(at: point, route: inspectorRoute)
            return true
        }

        guard interactionPolicy.route(.pointerBegan) == .device else {
            gestureSuppressed = true
            return false
        }
        // ⌥ (or a ⌥ drag) belongs to the multi-finger layer: no single finger under it.
        guard !multiTouch.claimsPointer else {
            gestureSuppressed = true
            return false
        }
        pointerActive = workspace.pointerBegan(at: point)
        guard pointerActive else {
            gestureSuppressed = true
            return false
        }
        mirrorFocused = true
        gestureRoute = .device
        touch.began(at: point, time: MirrorTouchClock.now)
        return true
    }

    /// The touch ring over a device screen that takes touches; the system pointer anywhere else
    /// (the frame, an inspector hovering elements, a screen not ready for input). While an agent
    /// holds the device the ring carries an X in the agent's color, over the screen only.
    private var touchPointerStyle: PointerStyle? {
        if let blockedColor = workspace.touchBlock?.color, interactionPolicy.route(.pointerBegan) == .device {
            guard touchPointerShape != nil, let pointerShape, pointerOverScreen else { return nil }
            return MirrorTouchPointer.style(shape: pointerShape, pressed: false, blocked: blockedColor)
        }
        guard touchPointerShape != nil,
              let pointerShape,
              pointerOverScreen || pointerActive,
              !gestureSuppressed,
              interactionPolicy.route(.pointerBegan) == .device,
              workspace.mirrorTakesTouches,
              !workspace.refusesInput
        else { return nil }
        return MirrorTouchPointer.style(shape: pointerShape, pressed: pointerActive)
    }

    /// Whether the device screen lies within `frameReach` of a view point off it.
    private func approachesScreen(_ location: CGPoint) -> Bool {
        for radius in [Self.frameReach / 2, Self.frameReach] {
            for step in 0 ..< 8 {
                let angle = Double(step) * .pi / 4
                let probe = CGPoint(x: location.x + radius * cos(angle), y: location.y + radius * sin(angle))
                if devicePoint(probe) != nil { return true }
            }
        }
        return false
    }

    /// The device point where the drag from `outside` to `inside` crosses onto the screen
    /// (`ScreenEdgeEntry`, shared with Trail Remote), or nil while `inside` is still off it.
    private func screenEntry(from outside: CGPoint, to inside: CGPoint) -> CGPoint? {
        ScreenEdgeEntry.point(from: outside, to: inside, devicePoint: devicePoint)
    }

    private func recordGestureDistance(to point: CGPoint) {
        guard let pointerStart else { return }
        gestureMaximumDistance = max(
            gestureMaximumDistance,
            hypot(point.x - pointerStart.x, point.y - pointerStart.y)
        )
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard mirrorFocused,
              interactionPolicy.route(.type) == .device
        else { return .ignored }
        if workspace.refusesKeyInput() { return .handled }
        guard workspace.isReady else { return .ignored }
        if handleQuickNav(press) { return .handled }
        guard press.phase != .up else { return .ignored }
        if press.key == .escape, press.modifiers.isEmpty, workspace.screenReader.takesEscape {
            // A held key repeats; one press goes back once.
            if press.phase == .down { workspace.screenReader.perform(.escape) }
            return .handled
        }
        guard let input = ScreenKeyboardInputMapper.input(
            key: press.key,
            characters: press.characters,
            modifiers: press.modifiers
        ) else { return .ignored }

        let expectedDeviceID = workspace.device.id
        let accepted = textPump.enqueue(
            input,
            sender: { [workspace, textPump] queuedInput in
                try await Self.sendKeyboardInput(
                    queuedInput,
                    to: workspace,
                    through: textPump,
                    expectedDeviceID: expectedDeviceID
                )
            },
            onFailure: { error in
                if error is CancellationError {
                    DesktopLog.runtime.debug(
                        "Mirror text input cancelled device=\(expectedDeviceID, privacy: .id)"
                    )
                } else {
                    DesktopLog.runtime.error(
                        "Mirror text input failed device=\(expectedDeviceID, privacy: .id) error=\(error: error)"
                    )
                }
            }
        )
        guard accepted else {
            DesktopLog.runtime.debug(
                "Mirror text input rejected device=\(expectedDeviceID, privacy: .id) buffered_utf8_bytes=\(self.textPump.bufferedUTF8ByteCount, privacy: .public)"
            )
            return .handled
        }
        return .handled
    }

    /// Whether Quick Nav took the key; the ones it leaves go to the device's keyboard.
    private func handleQuickNav(_ press: KeyPress) -> Bool {
        let reader = workspace.screenReader
        guard reader.isEnabled, let arrow = ScreenReaderArrow(press.key) else { return false }
        let outcome = press.phase == .up
            ? quickNav.released(arrow, isOn: reader.isQuickNavOn)
            : quickNav.pressed(arrow, modifiers: press.modifiers, isOn: reader.isQuickNavOn)
        switch outcome {
        case .passThrough: return false
        case .taken: break
        case .toggle: reader.setQuickNav(!reader.isQuickNavOn)
        case let .run(command): reader.perform(command)
        }
        return true
    }

    @MainActor
    private static func sendKeyboardInput(
        _ input: ScreenKeyboardInput,
        to workspace: DeviceWorkspaceController,
        through pump: ScreenTextPump,
        expectedDeviceID: String
    ) async throws {
        while !workspace.acceptsInput || workspace.pointerIsDown {
            guard pump.isAccepting,
                  workspace.isReady,
                  workspace.device.id == expectedDeviceID
            else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }

        guard pump.isAccepting,
              workspace.device.id == expectedDeviceID
        else { throw CancellationError() }
        switch input {
        case let .text(text):
            workspace.type(text)
        case let .key(key):
            workspace.pressKey(key)
        }

        // Keyboard actions start an operation synchronously but intentionally expose no
        // completion handle. Waiting prevents the next queued event from being discarded as
        // concurrent input and preserves the host key order.
        while case .running = workspace.inputState {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func maintainTextInputOwnership(_ ownership: TextInputOwnership) async {
        await textPump.cancelAndWait()
        guard !Task.isCancelled,
              textInputOwnership == ownership,
              ownership.route == .device
        else { return }
        textPump.activate()

        do {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(3_600))
            }
        } catch is CancellationError {
            DesktopLog.runtime.debug(
                "Mirror text ownership ended device=\(ownership.deviceID, privacy: .id)"
            )
        } catch {
            DesktopLog.runtime.debug(
                "Mirror text ownership wait failed device=\(ownership.deviceID, privacy: .id) error=\(error: error)"
            )
        }
        textPump.cancel()
        await textPump.cancelAndWait()
    }

    private func suppressGestureUntilPointerUp() {
        if pointerActive {
            workspace.pointerCancelled()
            touch.clear()
            pointerActive = false
        }
        gestureSuppressed = true
        clearInspectionHover()
    }

    private func interactionPolicyChanged(to policy: MirrorInteractionPolicy) {
        clearInspectionHover()
        guard let gestureRoute else { return }

        let routeStillOwnsGesture: Bool
        switch gestureRoute {
        case .device:
            routeStillOwnsGesture = policy.route(.pointerMoved) == .device
        case .accessibilityInspector, .perceptionInspector:
            routeStillOwnsGesture = policy.route(.hover) == gestureRoute
        case .ignored:
            routeStillOwnsGesture = false
        }
        guard !routeStillOwnsGesture else { return }
        suppressGestureUntilPointerUp()
    }

    private func routeInspectionHover(at point: CGPoint?, route: MirrorInteractionRoute) {
        switch route {
        case .accessibilityInspector:
            workspace.perception.hover(at: nil)
            workspace.accessibility.elements.hover(at: point)
        case .perceptionInspector:
            workspace.accessibility.elements.hover(at: nil)
            workspace.perception.hover(at: point)
        case .device, .ignored:
            clearInspectionHover()
        }
    }

    private func routeInspectionSelection(at point: CGPoint, route: MirrorInteractionRoute) {
        switch route {
        case .accessibilityInspector:
            workspace.accessibility.elements.select(at: point)
        case .perceptionInspector:
            workspace.perception.select(at: point)
        case .device, .ignored:
            break
        }
    }

    private func clearInspectionHover() {
        workspace.accessibility.elements.hover(at: nil)
        workspace.perception.hover(at: nil)
    }

    private struct TextInputOwnership: Hashable {
        let workspaceID: ObjectIdentifier
        let deviceID: String
        let route: MirrorInteractionRoute
    }
}

extension View {
    func mirrorInputSurface(
        workspace: DeviceWorkspaceController,
        touch: Binding<TouchTrail>,
        backgroundDrag: MirrorBackgroundDrag? = nil,
        touchPointerShape: ((CGPoint) -> CGAffineTransform?)? = nil,
        viewPoint: ((CGPoint) -> CGPoint?)? = nil,
        screenAspect: (() -> Double?)? = nil,
        devicePoint: @escaping (CGPoint) -> CGPoint?
    ) -> some View {
        modifier(MirrorInputSurface(
            workspace: workspace,
            devicePoint: devicePoint,
            touch: touch,
            backgroundDrag: backgroundDrag,
            touchPointerShape: touchPointerShape,
            viewPoint: viewPoint,
            screenAspect: screenAspect
        ))
    }
}

/// A drag that starts off the device screen: `began` says whether it is taken, `changed` gets
/// the translation from the start.
struct MirrorBackgroundDrag {
    let began: () -> Bool
    let changed: (CGSize) -> Void
    let ended: () -> Void
}
