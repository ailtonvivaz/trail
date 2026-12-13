/// A Session connection whose `accessibility` element input resolves on the very tree Perception
/// reads (Android: one AccessibilityService answers both). The Runtime may then ground a query
/// on Perception itself when the platform's own exact search finds nothing — the tolerant search
/// (D8) without a second matcher on the device.
package protocol PerceptionTreeElementInput: Sendable {}

/// The tolerant re-grounding (D8) for providers that match element input exactly on the device.
enum TolerantElementRegrounding {
    /// The request to dispatch again after the platform answered `target_not_found`: the query
    /// resolved on Perception, tolerantly and uniquely, then sent as the element's exact native
    /// target. `nil` when Perception has no tolerant match either (the original error stands) or
    /// finds an exact one the platform missed (the tree moved; retrying would hide that).
    /// A tolerant search left with several candidates throws `target_ambiguous`.
    static func retryRequest(
        for request: InputActionRequest,
        applicationID: String,
        in snapshot: PerceptionSnapshot
    ) throws -> PlatformInputActionRequest? {
        guard case let .element(action) = request.action else { return nil }
        // A multi-touch element action is grounded in the Runtime to a physical gesture: the
        // platform never resolves its query, so there is nothing to retry.
        // A text edit must never acquire a new destination when the original one disappears.
        switch action {
        case .multiTouch, .fill, .type: return nil
        default: break
        }
        let resolved: ResolvedElementQuery
        do {
            resolved = try ElementQueryResolver.resolve(action.query, in: snapshot)
        } catch let error as TrailError where error.code == .targetNotFound {
            return nil
        }
        guard resolved.matchedBy == .tolerant else { return nil }
        return PlatformInputActionRequest(
            actionID: request.actionID,
            action: .element(platformAction(action, applicationID: applicationID, target: resolved.nativeTarget))
        )
    }

    /// How a grounded query matched in `snapshot`, for the receipt of a path that grounded on it.
    static func matchKind(_ query: ElementQuery, in snapshot: PerceptionSnapshot) -> ElementMatchKind? {
        if case let .found(_, _, kind) = ElementQueryResolver.select(query, in: snapshot) {
            return kind
        }
        return nil
    }

    static func platformAction(
        _ action: ElementInputAction,
        applicationID: String,
        target: ElementTarget
    ) -> PlatformElementInputAction {
        switch action {
        case .tap: .tap(applicationID: applicationID, target: target)
        case .doubleTap: .doubleTap(applicationID: applicationID, target: target)
        case let .longPress(_, _, duration):
            .longPress(applicationID: applicationID, target: target, duration: duration)
        case let .type(_, _, text): .type(applicationID: applicationID, target: target, text: text)
        case let .fill(_, _, text): .fill(applicationID: applicationID, target: target, text: text)
        case .multiTouch:
            preconditionFailure("A multi-touch element action is grounded to a physical request.")
        }
    }
}

extension PlatformActionResult {
    /// The same result, its resolution saying how the element was found.
    func matched(by kind: ElementMatchKind) -> PlatformActionResult {
        PlatformActionResult(
            resolution: resolution?.matched(by: kind),
            resolutionNanoseconds: resolutionNanoseconds,
            dispatchNanoseconds: dispatchNanoseconds,
            touches: touches
        )
    }
}
