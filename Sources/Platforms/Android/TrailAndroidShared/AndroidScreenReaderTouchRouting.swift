import TrailRuntime

/// With TalkBack exploring by touch, a touch goes to the device's own input as a person's
/// finger would, so TalkBack's filter sees it (a tap focuses, a double tap activates). Typing,
/// keys and system actions keep the Runner path; with the reader off nothing changes. The
/// touch that focuses an element before its double tap or long press is the Runtime's
/// (`ScreenReaderTouch`), sent as an element tap of its own.
package enum AndroidScreenReaderTouchRouting {
    package struct Plan: Sendable, Hashable {
        /// The physical touch to dispatch through the device's own input.
        package let request: PlatformInputActionRequest
        /// A scroll past the reader: the swipe goes with two fingers, which TalkBack hands the
        /// app as a one-finger drag.
        package var twoFingers = false
    }

    /// `exploresTouch` is read only for touches (a key never pays the read); `viewport` only for
    /// element touches. A failed state read is the caller's to log and count as off.
    package static func plan(
        for request: PlatformInputActionRequest,
        exploresTouch: () async -> Bool,
        viewport: () async throws -> ScreenRect,
        isolation _: isolated (any Actor)? = #isolation
    ) async throws -> Plan? {
        switch request.action {
        case let .physical(action):
            switch action {
            case .tap, .doubleTap, .longPress, .swipe, .drag:
                guard await exploresTouch() else { return nil }
                var plan = Plan(request: physical(action, like: request))
                if case .swipe = action { plan.twoFingers = request.scrollsPastScreenReader }
                return plan
            case .typeFocused, .pressKey, .home, .back, .appSwitcher, .shake, .pressButton, .multiTouch:
                return nil
            }
        case let .element(action):
            switch action {
            case .tap, .doubleTap, .longPress: break
            case .type, .fill: return nil
            }
            guard await exploresTouch() else { return nil }
            let point = try touchPoint(of: request.grounding, in: try await viewport())
            switch action {
            case .tap:
                return Plan(request: physical(.tap(point: point), like: request))
            case .doubleTap:
                return Plan(request: physical(.doubleTap(point: point), like: request))
            case let .longPress(_, _, duration):
                return Plan(request: physical(.longPress(point: point, duration: duration), like: request))
            case .type, .fill:
                return nil
            }
        }
    }

    /// The element's activation point, its frame's centre otherwise, normalized to the viewport
    /// and clamped to it.
    static func touchPoint(of grounding: GroundedElement?, in viewport: ScreenRect) throws -> NormalizedPoint {
        guard let grounding else {
            throw TrailError(
                code: .internal,
                message: "An element touch with the screen reader on needs the element the Runtime resolved."
            )
        }
        let frame = grounding.signature.frameInScreenPoints
        let point = try grounding.activationPointInScreenPoints
            ?? (try ScreenPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2))
        guard viewport.width > 0, viewport.height > 0 else {
            throw TrailError(code: .deviceNotReady, message: "The Android display has no size yet.")
        }
        return try NormalizedPoint(
            x: min(max((point.x - viewport.x) / viewport.width, 0), 1),
            y: min(max((point.y - viewport.y) / viewport.height, 0), 1)
        )
    }

    private static func physical(
        _ action: PhysicalInputAction,
        like request: PlatformInputActionRequest
    ) -> PlatformInputActionRequest {
        PlatformInputActionRequest(actionID: request.actionID, action: .physical(action))
    }
}
