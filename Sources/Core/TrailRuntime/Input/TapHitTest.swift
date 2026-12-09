import Foundation

/// The one rule for what a hit-test at a target's touch point means, shared by every platform that
/// hit-tests before a tap, by the element wait and by the scroll until an element (CLI and MCP get
/// the same answer). The refusal reasons are stable codes in the existing `targetNotActionable`
/// error: `target_covered` (something else holds the point), `target_not_hittable` (the tree says
/// the element cannot take a touch) and `target_moved` (the geometry changed between resolving the
/// target and touching it).
public enum TapRefusalReason {
    public static let covered = "target_covered"
    public static let notHittable = "target_not_hittable"
    public static let moved = "target_moved"
}

public enum TapHitTest {
    /// Slack, in points, when a platform reports a frame a hair different from the snapshot's (rounding).
    public static let frameTolerance = 2.0

    public enum Verdict: Sendable, Hashable {
        /// The occupant is the target, or its content.
        case clear
        /// The platform answered an element that does not even hold the touch point (a stale or ancestor
        /// answer, a toolbar item's neighbour): it proves nothing about the target, so the touch goes on.
        case unrelatedOccupant(frame: ScreenRect)
        /// The occupant is the same element as the target but drawn somewhere else: the screen moved
        /// after the target was resolved.
        case moved(current: ScreenRect)
        /// Something else holds the point; `cause` names it.
        case covered(cause: String)
    }

    /// Where the platform would touch the element: its activation point, else the centre of its frame.
    public static func touchPoint(of grounding: GroundedElement) -> ScreenPoint? {
        if let activation = grounding.activationPointInScreenPoints { return activation }
        let frame = grounding.signature.frameInScreenPoints
        guard !frame.isEmpty else { return nil }
        return try? ScreenPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
    }

    /// Judges what the hit-test found at `point`. `name` is how the platform names the occupant for the caller.
    public static func judge(
        _ grounding: GroundedElement,
        occupant: ElementSignature,
        name: String,
        at point: ScreenPoint,
        accessibilityProcessID: Int64? = nil
    ) -> Verdict {
        let frame = occupant.frameInScreenPoints
        if !frame.isEmpty, !contains(frame, point, slack: 1) {
            return .unrelatedOccupant(frame: frame)
        }
        guard grounding.isHit(by: occupant, accessibilityProcessID: accessibilityProcessID) else {
            return .covered(cause: name)
        }
        // Only the element itself says where it is: a child (the text inside a button) lies inside it.
        let target = grounding.signature.frameInScreenPoints
        if GroundedElement.sameIdentity(grounding.signature, occupant),
           !frame.isEmpty,
           !contained(frame, in: target, slack: frameTolerance),
           moved(from: target, to: frame)
        {
            return .moved(current: frame)
        }
        return .clear
    }

    /// The wait/scroll reading of a verdict: only a real cover counts; a moved target is a fresh read away.
    public static func coverage(of verdict: Verdict) -> ElementCoverage {
        if case let .covered(cause) = verdict { return .covered(cause: cause) }
        return .clear
    }

    public static func moved(from old: ScreenRect, to new: ScreenRect) -> Bool {
        abs(old.x - new.x) > frameTolerance || abs(old.y - new.y) > frameTolerance
            || abs(old.width - new.width) > frameTolerance || abs(old.height - new.height) > frameTolerance
    }

    // MARK: Refusals

    public static func coveredError(
        cause: String, elementID: String, actionID: String? = nil, extra: [TrailErrorDetail] = []
    ) -> TrailError {
        TrailError(
            code: .targetNotActionable,
            message: """
            "\(cause)" covers the element at the point that would activate it, so the tap would \
            land on it instead. Scroll the element into the clear and ask again.
            """,
            details: base(actionID: actionID, elementID: elementID)
                + [.init(key: "reason", value: TapRefusalReason.covered), .init(key: "cause", value: cause)]
                + extra
        )
    }

    /// `cause` is why the tree says no touch can land: `disabled`, `offscreen`, `no_activation_point`.
    public static func notHittableError(
        cause: String, message: String, elementID: String, actionID: String? = nil, extra: [TrailErrorDetail] = []
    ) -> TrailError {
        TrailError(
            code: .targetNotActionable,
            message: message,
            details: base(actionID: actionID, elementID: elementID)
                + [.init(key: "reason", value: TapRefusalReason.notHittable), .init(key: "cause", value: cause)]
                + extra
        )
    }

    public static func movedError(
        from old: ScreenRect, to new: ScreenRect, elementID: String, actionID: String? = nil
    ) -> TrailError {
        TrailError(
            code: .targetNotActionable,
            message: """
            The element moved on screen after it was resolved, so the touch point is stale and nothing \
            was tapped. Ask again to read it where it is now.
            """,
            retryable: true,
            details: base(actionID: actionID, elementID: elementID) + [
                .init(key: "reason", value: TapRefusalReason.moved),
                .init(key: "frame", value: describe(old)),
                .init(key: "currentFrame", value: describe(new)),
            ]
        )
    }

    private static func base(actionID: String?, elementID: String) -> [TrailErrorDetail] {
        var details: [TrailErrorDetail] = []
        if let actionID { details.append(.init(key: "actionId", value: actionID)) }
        details.append(.init(key: "elementId", value: elementID))
        return details
    }

    private static func describe(_ rect: ScreenRect) -> String {
        String(format: "%.1f,%.1f,%.1f,%.1f", rect.x, rect.y, rect.width, rect.height)
    }

    private static func contains(_ rect: ScreenRect, _ point: ScreenPoint, slack: Double) -> Bool {
        point.x >= rect.x - slack && point.x <= rect.x + rect.width + slack
            && point.y >= rect.y - slack && point.y <= rect.y + rect.height + slack
    }

    private static func contained(_ inner: ScreenRect, in outer: ScreenRect, slack: Double) -> Bool {
        inner.x >= outer.x - slack && inner.y >= outer.y - slack
            && inner.x + inner.width <= outer.x + outer.width + slack
            && inner.y + inner.height <= outer.y + outer.height + slack
    }
}
