import Foundation

/// What an element wait waits for: the element present, gone or actionable, or a text condition.
public enum ElementWaitUntil: String, Codable, Sendable, Hashable, CaseIterable {
    /// One target, by the tap's own resolution, whose frame meets the screen.
    case appears
    /// No candidate on screen: absent from the tree, or scrolled off it.
    case disappears
    /// On screen, enabled, frame stable across two reads, nothing on top of it.
    case actionable
    /// On screen and its value, label or title equals `text`.
    case hasText
}

/// The last thing an element wait saw. On a timeout it says why the element never qualified.
public enum ElementWaitState: String, Codable, Sendable, Hashable, CaseIterable {
    case notFound
    case ambiguous
    case offscreen
    case disabled
    /// Its frame moved between the last two reads.
    case moving
    /// Something else answers the hit-test at its activation point.
    case covered
    /// Not found, and a system surface (its window carries `systemOwner`) is drawn over the app:
    /// the element may exist behind it. The surface's own elements are in the snapshot.
    case systemOverlay
    case textMismatch
    case present
    case actionable
}

public struct ElementWaitCondition: Sendable, Hashable {
    public let query: ElementQuery
    public let until: ElementWaitUntil
    /// The text `hasText` waits for. Absent for every other condition.
    public let text: String?

    public init(query: ElementQuery, until: ElementWaitUntil, text: String? = nil) throws {
        if until == .hasText {
            guard let text,
                  !text.isEmpty,
                  text.lengthOfBytes(using: .utf8) <= InputLimits.maximumSelectorBytes,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "An element wait for text needs a non-empty text without control characters."
                )
            }
        } else if text != nil {
            throw TrailError(
                code: .invalidArgument,
                message: "`text` only applies to an element wait until hasText."
            )
        }
        self.query = query
        self.until = until
        self.text = text
    }
}

/// The element as one read saw it, reduced to what the wait reports. Platform identities never
/// cross this seam.
public struct ElementWaitElement: Sendable, Hashable {
    public let accessibilityIdentifier: String?
    public let label: String?
    public let title: String?
    public let value: String?
    public let role: PerceptionRole?
    public let frameInScreenPoints: ScreenRect?
    /// `nil` when the surface does not say.
    public let enabled: Bool?
    public let onScreen: Bool
    /// Where a tap would land, normalized. The hit-test asks what sits here.
    public let activationPoint: NormalizedPoint?

    public init(
        accessibilityIdentifier: String? = nil,
        label: String? = nil,
        title: String? = nil,
        value: String? = nil,
        role: PerceptionRole? = nil,
        frameInScreenPoints: ScreenRect? = nil,
        enabled: Bool? = nil,
        onScreen: Bool,
        activationPoint: NormalizedPoint? = nil
    ) {
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
        self.title = title
        self.value = value
        self.role = role
        self.frameInScreenPoints = frameInScreenPoints
        self.enabled = enabled
        self.onScreen = onScreen
        self.activationPoint = activationPoint
    }
}

/// One read of the queried element on the surface that resolves the tap.
public struct ElementSighting: Sendable, Hashable {
    public enum Selection: Sendable, Hashable {
        case notFound
        case ambiguous(candidateCount: Int)
        case found(ElementWaitElement, candidateCount: Int)
    }

    public let selection: Selection
    public let matchedBy: ElementMatchKind?
    /// Candidates whose frame meets the screen, selected or not. `disappears` waits for zero.
    public let onScreenCandidateCount: Int
    /// The element a tap would reach, for the platform hit-test. Absent when nothing was found.
    public let grounding: GroundedElement?
    /// What the tap's own tree rule says is drawn over the element (`ElementQueryResolver`).
    public let treeCoveredBy: String?
    /// Who draws a system surface over the app when the query found nothing at all (the tap's
    /// `system_overlay_present` rule, `ElementQueryResolver.systemOverlayOwner`).
    public let systemOverlayOwner: String?

    public init(
        selection: Selection,
        matchedBy: ElementMatchKind?,
        onScreenCandidateCount: Int,
        grounding: GroundedElement? = nil,
        treeCoveredBy: String? = nil,
        systemOverlayOwner: String? = nil
    ) {
        self.selection = selection
        self.matchedBy = matchedBy
        self.onScreenCandidateCount = onScreenCandidateCount
        self.grounding = grounding
        self.treeCoveredBy = treeCoveredBy
        self.systemOverlayOwner = systemOverlayOwner
    }

    public var candidateCount: Int {
        switch selection {
        case .notFound: 0
        case let .ambiguous(count): count
        case let .found(_, count): count
        }
    }

    public var element: ElementWaitElement? {
        if case let .found(element, _) = selection { return element }
        return nil
    }
}

/// What the hit-test found at the element's activation point.
public enum ElementCoverage: Sendable, Hashable {
    case clear
    /// The platform probed the point but could not confirm a touch recipient.
    /// Keep observing without naming a cover or moving the screen.
    case unconfirmed
    /// `cause` names what is on top (its label or role), for the caller.
    case covered(cause: String)
}

/// The answer of an element wait.
public struct ElementWaitOutcome: Sendable, Hashable {
    public let until: ElementWaitUntil
    public let satisfied: Bool
    public let state: ElementWaitState
    public let matchedBy: ElementMatchKind?
    /// For `hasText`: whether the text matched exactly or only tolerantly.
    public let textMatchedBy: ElementMatchKind?
    public let candidateCount: Int
    public let element: ElementWaitElement?
    /// What covered the element, when `state` is `covered`.
    public let coveredBy: String?
    /// Who draws the system surface over the app, when `state` is `systemOverlay`.
    public let systemOwner: String?

    public init(
        until: ElementWaitUntil,
        satisfied: Bool,
        state: ElementWaitState,
        matchedBy: ElementMatchKind?,
        textMatchedBy: ElementMatchKind? = nil,
        candidateCount: Int,
        element: ElementWaitElement?,
        coveredBy: String? = nil,
        systemOwner: String? = nil
    ) {
        self.until = until
        self.satisfied = satisfied
        self.state = state
        self.matchedBy = matchedBy
        self.textMatchedBy = textMatchedBy
        self.candidateCount = candidateCount
        self.element = element
        self.coveredBy = coveredBy
        self.systemOwner = systemOwner
    }
}

/// Pure judgement of one read against a condition. The wait loop owns time; this owns meaning.
enum ElementWaitEvaluator {
    /// Two reads whose frames differ by at most this many points count as the same place
    /// (about 0.005 of a normalized screen on a phone).
    static let stabilityTolerancePoints: Double = 2

    /// The verdict before any hit-test. `needsCoverage` means everything else qualified and only
    /// the hit-test can still say no.
    struct Verdict: Sendable, Hashable {
        let state: ElementWaitState
        let satisfied: Bool
        let needsCoverage: Bool
        let textMatchedBy: ElementMatchKind?
    }

    static func evaluate(
        _ sighting: ElementSighting,
        condition: ElementWaitCondition,
        previousFrame: ScreenRect?
    ) -> Verdict {
        if condition.until == .disappears {
            let state: ElementWaitState = switch sighting.selection {
            case .notFound: .notFound
            case .ambiguous, .found:
                sighting.onScreenCandidateCount == 0 ? .offscreen : .present
            }
            return Verdict(
                state: state,
                satisfied: sighting.onScreenCandidateCount == 0,
                needsCoverage: false,
                textMatchedBy: nil
            )
        }
        switch sighting.selection {
        case .notFound:
            // Nothing matched while a system surface covers the app: not "absent", the app is
            // behind the surface. The wait keeps going (the user may answer it).
            let state: ElementWaitState = sighting.systemOverlayOwner == nil ? .notFound : .systemOverlay
            return Verdict(state: state, satisfied: false, needsCoverage: false, textMatchedBy: nil)
        case .ambiguous:
            return Verdict(state: .ambiguous, satisfied: false, needsCoverage: false, textMatchedBy: nil)
        case let .found(element, _):
            guard element.onScreen else {
                return Verdict(state: .offscreen, satisfied: false, needsCoverage: false, textMatchedBy: nil)
            }
            switch condition.until {
            case .appears, .disappears:
                return Verdict(state: .present, satisfied: true, needsCoverage: false, textMatchedBy: nil)
            case .hasText:
                let match = condition.text.flatMap {
                    ElementTextMatching.match([element.value, element.label, element.title], $0)
                }
                return Verdict(
                    state: match == nil ? .textMismatch : .present,
                    satisfied: match != nil,
                    needsCoverage: false,
                    textMatchedBy: match
                )
            case .actionable:
                // The tap lands on the activation point: a sliver on screen with its centre off
                // it (a row half under the top edge after a scroll) is not actionable yet. The
                // tap's resolver refuses the same element as `offscreen` (measured on the Expo
                // sample: "actionable" at y = -43).
                guard element.activationPoint != nil else {
                    return Verdict(state: .offscreen, satisfied: false, needsCoverage: false, textMatchedBy: nil)
                }
                if element.enabled == false {
                    return Verdict(state: .disabled, satisfied: false, needsCoverage: false, textMatchedBy: nil)
                }
                guard let frame = element.frameInScreenPoints,
                      let previousFrame,
                      isStable(frame, previousFrame)
                else {
                    return Verdict(state: .moving, satisfied: false, needsCoverage: false, textMatchedBy: nil)
                }
                return Verdict(state: .actionable, satisfied: true, needsCoverage: true, textMatchedBy: nil)
            }
        }
    }

    /// Applies a hit-test answer to a verdict that asked for one. An unknown answer (`nil`: the
    /// surface could not hit-test) leaves the verdict standing; the caller logs why.
    static func applying(_ coverage: ElementCoverage?, to verdict: Verdict) -> (Verdict, String?) {
        if verdict.needsCoverage, coverage == .unconfirmed {
            return (Verdict(state: .present, satisfied: false, needsCoverage: false, textMatchedBy: nil), nil)
        }
        guard verdict.needsCoverage, case let .covered(cause) = coverage else {
            return (verdict, nil)
        }
        return (
            Verdict(state: .covered, satisfied: false, needsCoverage: false, textMatchedBy: nil),
            cause
        )
    }

    static func isStable(_ current: ScreenRect, _ previous: ScreenRect) -> Bool {
        abs(current.x - previous.x) <= stabilityTolerancePoints
            && abs(current.y - previous.y) <= stabilityTolerancePoints
            && abs(current.width - previous.width) <= stabilityTolerancePoints
            && abs(current.height - previous.height) <= stabilityTolerancePoints
    }

    /// Whether a frame meets the viewport (any overlap). An element scrolled off the tree but
    /// kept by it does not count as on screen.
    static func meetsViewport(_ frame: ScreenRect, _ viewport: ScreenRect) -> Bool {
        frame.width > 0 && frame.height > 0
            && frame.x < viewport.x + viewport.width
            && frame.x + frame.width > viewport.x
            && frame.y < viewport.y + viewport.height
            && frame.y + frame.height > viewport.y
    }

    /// The activation point or frame centre, normalized to the viewport.
    static func normalizedPoint(
        _ point: ScreenPoint?,
        orCentreOf frame: ScreenRect,
        in viewport: ScreenRect
    ) -> NormalizedPoint? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let x = ((point?.x ?? frame.x + frame.width / 2) - viewport.x) / viewport.width
        let y = ((point?.y ?? frame.y + frame.height / 2) - viewport.y) / viewport.height
        guard (0 ... 1).contains(x), (0 ... 1).contains(y) else { return nil }
        return try? NormalizedPoint(x: x, y: y)
    }
}
