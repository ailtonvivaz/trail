import Foundation

/// The one scroll algorithm. Pure over its reads and swipes, so CLI, MCP, Desktop and `scrollIntoView` run exactly this, and tests run
/// it without a device.
///
/// It swipes inside the container, not the screen centre; it stops at the end of the list instead
/// of spending every swipe; the direction comes from where the target is; and "reached" means the
/// element wait's own verdict: on screen, enabled, steady, not covered — never "inside the
/// viewport" (a target behind a tab bar is not reached). A target seen but
/// covered or cut by an edge is brought into the clear band by one slow swipe sized from its own
/// geometry (`correction`), never by another page that carries it past.
enum ScrollEngine {
    /// How much of the container one swipe moves: SimDeck's 0.78→0.22 is ~56%.
    /// 60% of the container keeps an overlap so nothing is skipped.
    static let pageFraction = 0.6
    /// Corrective swipes (the target seen, but covered or cut by an edge) before giving up.
    static let maximumCorrections = 3
    /// A corrective swipe travels at most this share of the clear band, so it starts and ends
    /// inside it (never on a bar).
    static let correctionBandFraction = 0.8
    /// Slower than a page swipe: the content follows the finger and stops with it, with little
    /// momentum, so the target lands where it was aimed (a page swipe carried the target from
    /// under the tab bar to under the navigation bar).
    static let correctionMilliseconds: UInt64 = 700
    /// A target closer than this to the centre of the clear band needs no correction.
    static let correctionSlackPoints = 4.0
    /// The smallest swipe a turn back after an overshoot uses.
    static let minimumFraction = 0.1
    /// Turns back after an overshoot before giving up.
    static let maximumOvershootReversals = 4
    /// Slow enough to carry little momentum, the way SimDeck drives `scrollUntilVisible`.
    static let swipeMilliseconds: UInt64 = 350
    /// Share of a scroller's visible height left out at its top and at its bottom by the second try
    /// of a swipe that moved nothing.
    static let centralBandTopInset = 0.25
    static let centralBandBottomInset = 0.12
    /// A read that a concurrent mutation made stale is retried after this pause.
    static let staleReadPauseNanoseconds: UInt64 = 50_000_000

    struct Gesture: Sendable, Hashable {
        let from: NormalizedPoint
        let to: NormalizedPoint
        let duration: InputDuration
    }

    /// Reads the application's Perception now.
    typealias Read = @Sendable () async throws -> PerceptionSnapshot
    /// Performs one swipe and returns the settled snapshot after it, when the completion read one.
    typealias Swipe = @Sendable (Gesture) async throws -> PerceptionSnapshot?
    typealias ProbeCoverage = @Sendable (GroundedElement) async throws -> ElementCoverage?

    static func run(
        _ request: ScrollRequest,
        applicationID: String,
        deadline: UInt64,
        clock: any RuntimeClock,
        read: @escaping Read,
        swipe: @escaping Swipe,
        probeCoverage: @escaping ProbeCoverage,
        swipeChangedScreen: @escaping @Sendable () async -> Bool = { false }
    ) async throws -> ScrollResult {
        var state = RunState(request: request)

        func readFresh() async throws -> PerceptionSnapshot {
            while true {
                try Task.checkCancellation()
                guard clock.now() < deadline else { throw state.failure(.timeout, "The scroll ran out of time.", reason: "timeout") }
                do {
                    return try await read()
                } catch let error as TrailError where error.code == .observationStale {
                    // Someone's input ran during the read; it says nothing about the list.
                    RuntimeLog.debug(category: "scroll", "scroll_read_stale swipes=\(state.swipes, privacy: .public)")
                    let wake = min(deadline, clock.now().addingReportingOverflow(staleReadPauseNanoseconds).partialValue)
                    try await clock.sleep(untilMonotonicNanoseconds: wake)
                }
            }
        }

        var snapshot = try await readFresh()
        var previousFrame: ScreenRect?

        /// One corrective swipe that moves `element` to the middle of the container's clear band.
        /// Returns `true` when it swiped (the caller reads again), `false` when no correction applies
        /// and `mustMove` is false. A target that cannot be moved into the clear fails `covered`.
        func correct(toward element: PerceptionElement, coveredBy: String?, mustMove: Bool = true) async throws -> Bool {
            func refuse(_ message: String) -> TrailError {
                state.failure(
                    .targetNotActionable,
                    message,
                    reason: TapRefusalReason.covered,
                    extra: coveredBy.map { [.init(key: "cause", value: $0)] } ?? []
                )
            }
            guard let container = try state.container(in: snapshot, target: element),
                  let band = clearBand(in: snapshot, container: container, target: element)
            else {
                // No clear band to aim at: the caller falls back to an ordinary swipe.
                RuntimeLog.debug(category: "scroll", "scroll_correct_no_band swipes=\(state.swipes, privacy: .public)")
                return false
            }
            let scrollAxis = axis(of: state)
            guard state.corrections < maximumCorrections,
                  let gesture = correction(for: element.frameInScreenPoints, band: band, axis: scrollAxis,
                                           viewport: snapshot.geometry.viewportInScreenPoints)
            else {
                if mustMove {
                    throw refuse("The element sits under something drawn on top of it, and scrolling does not bring it into the clear.")
                }
                return false
            }
            let before = signature(of: container, in: snapshot)
            RuntimeLog.debug(
                category: "scroll",
                "scroll_correct swipes=\(state.swipes, privacy: .public) corrections=\(state.corrections, privacy: .public)"
            )
            let settled = try await swipe(gesture)
            state.swipes += 1
            state.corrections += 1
            state.containerID = container.elementID
            snapshot = if let settled { settled } else { try await readFresh() }
            previousFrame = nil
            // A list whose accessibility tree does not follow its scroll (a virtualized list drawn
            // by a cross-platform toolkit) leaves the signature as it was while the pixels moved:
            // when the swipe's own wait saw the screen change, the content moved.
            if let moved = state.resolvedContainer(in: snapshot), signature(of: moved, in: snapshot) == before,
               await !swipeChangedScreen()
            {
                let second = try await readFresh()
                snapshot = second
                if let again = state.resolvedContainer(in: second), signature(of: again, in: second) == before {
                    // The list cannot move further (its end): the element stays where it is.
                    if mustMove { throw refuse("The element sits under something drawn on top of it at the end of the list.") }
                    return false
                }
            }
            return true
        }

        while true {
            try Task.checkCancellation()
            guard clock.now() < deadline else {
                throw state.failure(.timeout, "The scroll ran out of time.", reason: "timeout")
            }

            var target: PerceptionElement?
            if let condition = request.until {
                let sighting = ElementSighting.perception(condition.query, in: snapshot)
                var verdict = ElementWaitEvaluator.evaluate(
                    sighting,
                    condition: condition,
                    previousFrame: previousFrame
                )
                previousFrame = sighting.element.flatMap { $0.onScreen ? $0.frameInScreenPoints : nil }
                var coveredBy: String?
                if verdict.needsCoverage, let cause = sighting.treeCoveredBy {
                    (verdict, coveredBy) = ElementWaitEvaluator.applying(.covered(cause: cause), to: verdict)
                } else if verdict.needsCoverage, let grounding = sighting.grounding {
                    do {
                        (verdict, coveredBy) = ElementWaitEvaluator.applying(
                            try await probeCoverage(grounding),
                            to: verdict
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Same rule as the element wait: an unanswered probe proves nothing.
                        RuntimeLog.debug(
                            category: "scroll",
                            "scroll_coverage_failed error=\((error as? TrailError)?.code.rawValue ?? String(describing: type(of: error)), privacy: .private)"
                        )
                    }
                }
                state.element = ElementWaitOutcome(
                    until: condition.until,
                    satisfied: verdict.satisfied,
                    state: verdict.state,
                    matchedBy: sighting.matchedBy,
                    textMatchedBy: verdict.textMatchedBy,
                    candidateCount: sighting.candidateCount,
                    element: sighting.element,
                    coveredBy: coveredBy,
                    systemOwner: verdict.state == .systemOverlay ? sighting.systemOverlayOwner : nil
                )
                if verdict.satisfied || verdict.state == .present {
                    // A row can have a point on the screen but outside its list. Centre a
                    // clipped row at most once, then check the touch recipient again.
                    if state.corrections == 0,
                       case let .found(element, _, _) = ElementQueryResolver.select(condition.query, in: snapshot),
                       let container = state.knownContainer(in: snapshot, target: element),
                       let band = clearBand(in: snapshot, container: container, target: element),
                       !band.holds(element.frameInScreenPoints, axis: axis(of: state)),
                       band.fits(element.frameInScreenPoints, axis: axis(of: state))
                    {
                        do {
                            if try await correct(toward: element, coveredBy: nil, mustMove: false) { continue }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            guard verdict.satisfied else { throw error }
                            RuntimeLog.debug(
                                category: "scroll",
                                "scroll_centre_failed error=\((error as? TrailError)?.code.rawValue ?? String(describing: type(of: error)), privacy: .private)"
                            )
                        }
                    }
                    if verdict.satisfied {
                        return state.result(applicationID: applicationID, snapshot: snapshot)
                    }
                }
                switch verdict.state {
                case .ambiguous:
                    throw state.failure(
                        .targetAmbiguous,
                        "The element query matched more than one live element; scrolling cannot pick one.",
                        reason: nil,
                        extra: [.init(key: "candidateCount", value: String(sighting.candidateCount))]
                    )
                case .disabled:
                    throw state.failure(
                        .targetNotActionable,
                        "The element is on screen but disabled; scrolling cannot enable it.",
                        reason: TapRefusalReason.notHittable,
                        extra: [.init(key: "cause", value: "disabled")]
                    )
                case .textMismatch:
                    throw state.failure(
                        .targetNotFound,
                        "The element is on screen, but its text is not the one asked for.",
                        reason: "text_mismatch"
                    )
                case .present:
                    // Poll an unconfirmed hit without spinning or swiping past the row.
                    let wake = min(deadline, clock.now().addingReportingOverflow(staleReadPauseNanoseconds).partialValue)
                    try await clock.sleep(untilMonotonicNanoseconds: wake)
                    snapshot = try await readFresh()
                    continue
                case .moving:
                    snapshot = try await readFresh()
                    continue
                case .covered, .offscreen:
                    // Seen but not reachable: under a bar, or cut by an edge (its touch point past
                    // it). Bring it into the clear by its own geometry instead of another page.
                    if case let .found(element, _, _) = ElementQueryResolver.select(condition.query, in: snapshot),
                       verdict.state == .covered || sighting.element?.onScreen == true
                    {
                        if try await correct(
                            toward: element,
                            coveredBy: coveredBy,
                            mustMove: verdict.state == .covered
                        ) { continue }
                        if verdict.state == .covered, state.coverFallbackUsed {
                            throw state.failure(
                                .targetNotActionable,
                                "The element came into view under something drawn on top of it.",
                                reason: TapRefusalReason.covered,
                                extra: coveredBy.map { [.init(key: "cause", value: $0)] } ?? []
                            )
                        }
                        // One ordinary swipe in the scroll's direction before giving up.
                        if verdict.state == .covered { state.coverFallbackUsed = true }
                    }
                // A system surface over the app (`systemOverlay`) scrolls like not found: the surface's
                // own long content may be what the agent scrolls.
                case .notFound, .systemOverlay, .actionable:
                    break
                }
                if case let .found(element, _, _) = ElementQueryResolver.select(condition.query, in: snapshot) {
                    target = element
                    try state.track(offscreenSide(of: element, in: snapshot))
                }
            } else if state.swipes >= 1 {
                return state.result(applicationID: applicationID, snapshot: snapshot)
            }

            guard let container = try state.container(in: snapshot, target: target) else {
                throw state.failure(
                    .scrollContainerNotFound,
                    request.within == nil
                        ? "Nothing on screen scrolls; Trail does not swipe blind. Name the container with `within`."
                        : "The `within` container is not in the tree.",
                    reason: nil
                )
            }
            if state.direction == nil {
                state.direction = autoDirection(for: target, in: snapshot) ?? .down
                state.directionFromTarget = target != nil
            }
            let direction = state.direction ?? .down

            // Android tells the end before any swipe: the container drops the scroll action. A list
            // that never exposes the action (a virtualized calendar drawn by a cross-platform
            // toolkit) tells it wrongly, so a direction the caller named is tried once: the swipe
            // that follows moves the content or, by the check below, proves the end.
            if !canMove(container, direction) {
                if request.direction != .auto, !state.triedBlockedDirection {
                    state.triedBlockedDirection = true
                } else {
                    if try state.handleEnd() { continue }
                    return state.result(applicationID: applicationID, snapshot: snapshot)
                }
            }
            guard state.swipes < request.maxSwipes else {
                throw state.failure(
                    .targetNotFound,
                    "The element did not come into view within \(request.maxSwipes) swipes.",
                    reason: "max_swipes"
                )
            }

            guard let gesture = gesture(
                in: container.frameInScreenPoints,
                viewport: snapshot.geometry.viewportInScreenPoints,
                direction: direction,
                fraction: state.nextFraction,
                centralBand: state.triedCentralBand
            ) else {
                throw state.failure(
                    .scrollContainerNotFound,
                    "The scroll container has no visible area to swipe in.",
                    reason: "container_offscreen"
                )
            }
            let before = signature(of: container, in: snapshot)
            state.lastFraction = state.nextFraction
            state.nextFraction = pageFraction
            let settled = try await swipe(gesture)
            state.swipes += 1
            state.containerID = container.elementID
            if let settled {
                snapshot = settled
            } else {
                snapshot = try await readFresh()
            }
            previousFrame = nil

            // iOS and the fallback: a swipe that moved nothing means the end. One more read
            // corroborates it, so a slow frame is not taken for the end (agent-device #1600).
            // A list whose accessibility tree does not follow its scroll (a virtualized list drawn
            // by a cross-platform toolkit) leaves the signature as it was while the pixels moved:
            // when the swipe's own wait saw the screen change, the content moved.
            if let moved = state.resolvedContainer(in: snapshot), signature(of: moved, in: snapshot) == before,
               await !swipeChangedScreen()
            {
                // The end is not proven by one band: a fixed bar over the first one would have eaten
                // the finger. Try once through the central band before giving up.
                if !state.triedCentralBand {
                    state.triedCentralBand = true
                    state.swipes -= 1
                    continue
                }
                let second = try await readFresh()
                if let again = state.resolvedContainer(in: second), signature(of: again, in: second) == before {
                    snapshot = second
                    if try state.handleEnd() { continue }
                    return state.result(applicationID: applicationID, snapshot: snapshot)
                }
                snapshot = second
            }
        }
    }

    // MARK: - State

    struct RunState {
        let request: ScrollRequest
        var swipes = 0
        var direction: ScrollDirection?
        /// The direction came from where the target was seen, so reversing it would be wrong.
        var directionFromTarget = false
        var reversedOnce = false
        /// A swipe was tried in a direction the container said it cannot move.
        var triedBlockedDirection = false
        /// The swipe that moved nothing was tried again through the scroller's central band.
        var triedCentralBand = false
        /// Corrective swipes taken (`correct(toward:)`).
        var corrections = 0
        /// A covered target with no clear band to aim at took its one ordinary swipe.
        var coverFallbackUsed = false
        var reachedEnd = false
        var nextFraction = ScrollEngine.pageFraction
        /// The fraction of the last swipe, halved when it carried the target past the screen.
        var lastFraction = ScrollEngine.pageFraction
        /// The edge the target was last seen beyond.
        var lastSide: ScrollDirection?
        var overshootReversals = 0
        var containerID: String?
        var containerStableID: String?
        var element: ElementWaitOutcome?

        init(request: ScrollRequest) {
            self.request = request
            direction = request.direction == .auto ? nil : request.direction
        }

        /// The end of the content in `direction`. Returns `true` to keep going the other way
        /// (`auto` without a seen target, once); otherwise ends the scroll: a page scroll returns,
        /// a scroll until an element fails with `end_of_list`.
        mutating func handleEnd() throws -> Bool {
            reachedEnd = true
            if request.direction == .auto, !directionFromTarget, !reversedOnce, request.until != nil,
               let current = direction
            {
                reversedOnce = true
                reachedEnd = false
                direction = current.reversed
                RuntimeLog.debug(category: "scroll", "scroll_end_reverse swipes=\(swipes, privacy: .public) to=\(current.reversed, privacy: .public)")
                return true
            }
            guard request.until != nil else { return false }
            throw failure(
                .targetNotFound,
                "The list ended without the element coming into view.",
                reason: "end_of_list"
            )
        }

        /// The target was beyond one edge and, after a swipe, is beyond the opposite one: the swipe
        /// carried it past the screen (a paging carousel snaps a whole page per fling; measured
        /// on a production app's paging carousel: the middle page was never shown). Turn toward it with
        /// half the last swipe, a bounded number of times.
        mutating func track(_ side: ScrollDirection?) throws {
            guard let side else { return }
            defer { lastSide = side }
            guard swipes > 0, let previous = lastSide, side == previous.reversed else { return }
            guard overshootReversals < ScrollEngine.maximumOvershootReversals else {
                throw failure(
                    .targetNotFound,
                    "Each swipe carried the element past the screen; it never came into view.",
                    reason: "overshoot"
                )
            }
            overshootReversals += 1
            direction = side
            directionFromTarget = true
            nextFraction = max(ScrollEngine.minimumFraction, lastFraction / 2)
            RuntimeLog.debug(
                category: "scroll",
                "scroll_overshoot swipes=\(swipes, privacy: .public) to=\(side, privacy: .public) fraction=\(nextFraction, privacy: .public)"
            )
        }

        func result(applicationID: String, snapshot: PerceptionSnapshot) -> ScrollResult {
            ScrollResult(
                applicationID: applicationID,
                outcome: ScrollOutcome(
                    swipes: swipes,
                    direction: direction ?? request.direction,
                    containerID: containerID,
                    reachedEnd: reachedEnd
                ),
                element: element,
                terminalSnapshot: snapshot
            )
        }

        func failure(
            _ code: TrailErrorCode,
            _ message: String,
            reason: String?,
            extra: [TrailErrorDetail] = []
        ) -> TrailError {
            var details: [TrailErrorDetail] = []
            if let reason { details.append(.init(key: "reason", value: reason)) }
            details.append(.init(key: "swipes", value: String(swipes)))
            details.append(.init(key: "direction", value: (direction ?? request.direction).rawValue))
            if let containerID { details.append(.init(key: "containerId", value: containerID)) }
            if let state = element?.state { details.append(.init(key: "state", value: state.rawValue)) }
            return TrailError(code: code, message: message, retryable: false, details: details + extra)
        }

        /// The container for this read: `within`, else the one already scrolled (by `stableId`),
        /// else the target's scrollable ancestor, else the largest scrollable on screen.
        mutating func container(in snapshot: PerceptionSnapshot, target: PerceptionElement?) throws -> PerceptionElement? {
            if let within = request.within {
                switch ElementQueryResolver.select(within, in: snapshot) {
                case let .found(element, _, _):
                    containerStableID = element.stableID
                    return element
                case let .ambiguous(count, _):
                    throw failure(
                        .targetAmbiguous,
                        "The `within` query matched more than one container.",
                        reason: nil,
                        extra: [.init(key: "candidateCount", value: String(count))]
                    )
                case .notFound:
                    return nil
                }
            }
            if let known = resolvedContainer(in: snapshot) { return known }
            // A container the platform names first; then one whose content visibly runs past the
            // screen, which is how a scrolling list looks on the iOS host tree (measured on the
            // native sample: a SwiftUI List is an `AXGroup` with no scroll role).
            let chosen = target.flatMap { ScrollEngine.scrollableAncestor(of: $0, in: snapshot) }
                ?? ScrollEngine.largestScrollable(in: snapshot)
                ?? target.flatMap { ScrollEngine.overflowingAncestor(of: $0, in: snapshot) }
                ?? ScrollEngine.largestOverflowing(in: snapshot)
                // Last: the screen itself, when the app's root holds rows past the edge and no
                // group wraps them (a React Native ScrollView is flat on the iOS host tree:
                // measured on the Expo sample).
                ?? ScrollEngine.overflowingRoot(in: snapshot)
            if let chosen, !ScrollEngine.isScrollable(chosen) {
                RuntimeLog.debug(category: "scroll", "scroll_container_by_overflow role=\(chosen.role, privacy: .public)")
            }
            containerStableID = chosen?.stableID
            return chosen
        }

        /// The container without choosing one: the one already scrolled, else the target's
        /// scrollable or overflowing ancestor. Never throws and never records a choice.
        func knownContainer(in snapshot: PerceptionSnapshot, target: PerceptionElement) -> PerceptionElement? {
            resolvedContainer(in: snapshot)
                ?? ScrollEngine.scrollableAncestor(of: target, in: snapshot)
                ?? ScrollEngine.overflowingAncestor(of: target, in: snapshot)
        }

        /// The container already chosen, found again in a new read by its `stableId`.
        func resolvedContainer(in snapshot: PerceptionSnapshot) -> PerceptionElement? {
            guard let containerStableID else { return nil }
            return snapshot.elements.first { $0.stableID == containerStableID }
        }
    }

    // MARK: - Pure rules

    /// The platform's own word wins: Android says `scrollable=false` on a ScrollView of a screen
    /// stacked behind the one in front (measured on a production app: three full-screen ScrollViews
    /// behind the real one). The role only counts when the platform says nothing (iOS).
    static func isScrollable(_ element: PerceptionElement) -> Bool {
        if let scrollable = element.scrollable { return scrollable }
        return element.role == .scrollView || element.role == .list
    }

    /// The nearest ancestor that scrolls and shows on screen. One scrolled wholly off it (a carousel
    /// above the fold) has nowhere to put a finger: what holds it has to scroll first.
    static func scrollableAncestor(of element: PerceptionElement, in snapshot: PerceptionSnapshot) -> PerceptionElement? {
        let viewport = snapshot.geometry.viewportInScreenPoints
        let byID = Dictionary(snapshot.elements.map { ($0.elementID, $0) }, uniquingKeysWith: { first, _ in first })
        var parentID = element.parentElementID
        while let id = parentID, let parent = byID[id] {
            if isScrollable(parent), visibleArea(parent.frameInScreenPoints, viewport) > 0 { return parent }
            parentID = parent.parentElementID
        }
        return nil
    }

    /// Roles that are never the scrolled content itself.
    private static let notContainers: Set<PerceptionRole> = [.keyboard, .tabBar, .navigationBar]
    /// The application and its windows: the screen, a container only as the last resort.
    private static let roots: Set<PerceptionRole> = [.application, .window]

    /// A container with at least two direct children, one of which runs past an edge of the
    /// screen: content larger than what shows. Only a fallback when nothing says it scrolls.
    static func isOverflowing(
        _ element: PerceptionElement,
        in snapshot: PerceptionSnapshot,
        allowingRoot: Bool = false
    ) -> Bool {
        guard !notContainers.contains(element.role),
              allowingRoot || !roots.contains(element.role)
        else { return false }
        let viewport = snapshot.geometry.viewportInScreenPoints
        let children = snapshot.elements.filter { $0.parentElementID == element.elementID }
        guard children.count >= 2 else { return false }
        let tolerance = 1.0
        return children.contains { child in
            let frame = child.frameInScreenPoints
            guard frame.width > 0, frame.height > 0 else { return false }
            return frame.y + frame.height > viewport.y + viewport.height + tolerance
                || frame.y < viewport.y - tolerance
                || frame.x + frame.width > viewport.x + viewport.width + tolerance
                || frame.x < viewport.x - tolerance
        }
    }

    /// The nearest ancestor whose content overflows the screen and that shows on it. A form section
    /// scrolled wholly past an edge holds fields beyond that edge too, yet it is not what scrolls.
    static func overflowingAncestor(of element: PerceptionElement, in snapshot: PerceptionSnapshot) -> PerceptionElement? {
        let viewport = snapshot.geometry.viewportInScreenPoints
        let byID = Dictionary(snapshot.elements.map { ($0.elementID, $0) }, uniquingKeysWith: { first, _ in first })
        var parentID = element.parentElementID
        while let id = parentID, let parent = byID[id] {
            if isOverflowing(parent, in: snapshot), visibleArea(parent.frameInScreenPoints, viewport) > 0 { return parent }
            parentID = parent.parentElementID
        }
        return nil
    }

    static func largestOverflowing(in snapshot: PerceptionSnapshot) -> PerceptionElement? {
        let viewport = snapshot.geometry.viewportInScreenPoints
        return snapshot.elements
            .filter { isOverflowing($0, in: snapshot) }
            .map { ($0, visibleArea($0.frameInScreenPoints, viewport)) }
            .filter { $0.1 > 0 }
            .max { $0.1 < $1.1 }?.0
    }

    /// The deepest application or window whose own children overflow the screen.
    static func overflowingRoot(in snapshot: PerceptionSnapshot) -> PerceptionElement? {
        snapshot.elements
            .filter { roots.contains($0.role) && isOverflowing($0, in: snapshot, allowingRoot: true) }
            .max { $0.depth < $1.depth }
    }

    static func largestScrollable(in snapshot: PerceptionSnapshot) -> PerceptionElement? {
        let viewport = snapshot.geometry.viewportInScreenPoints
        return snapshot.elements
            .filter(isScrollable)
            .map { ($0, visibleArea($0.frameInScreenPoints, viewport)) }
            .filter { $0.1 > 0 }
            // Ties keep document order: the outer container comes first.
            .max { $0.1 < $1.1 }?.0
    }

    /// Where an offscreen target sits relative to the viewport; `nil` when unknown or on screen.
    static func autoDirection(for target: PerceptionElement?, in snapshot: PerceptionSnapshot) -> ScrollDirection? {
        guard let frame = target?.frameInScreenPoints, frame.width > 0 || frame.height > 0 else { return nil }
        let viewport = snapshot.geometry.viewportInScreenPoints
        let centreX = frame.x + frame.width / 2
        let centreY = frame.y + frame.height / 2
        if centreY > viewport.y + viewport.height { return .down }
        if centreY < viewport.y { return .up }
        if centreX > viewport.x + viewport.width { return .right }
        if centreX < viewport.x { return .left }
        // Inside the viewport's span yet not reached (covered by a bar at an edge): move it
        // toward the middle, away from the nearer edge.
        return centreY > viewport.y + viewport.height / 2 ? .down : .up
    }

    /// The edge an element lies wholly beyond, by its centre; `nil` when its centre is on screen.
    static func offscreenSide(of element: PerceptionElement, in snapshot: PerceptionSnapshot) -> ScrollDirection? {
        let frame = element.frameInScreenPoints
        guard frame.width > 0 || frame.height > 0 else { return nil }
        let viewport = snapshot.geometry.viewportInScreenPoints
        let centreX = frame.x + frame.width / 2
        let centreY = frame.y + frame.height / 2
        if centreY > viewport.y + viewport.height { return .down }
        if centreY < viewport.y { return .up }
        if centreX > viewport.x + viewport.width { return .right }
        if centreX < viewport.x { return .left }
        return nil
    }

    // MARK: - Correction

    enum Axis { case vertical, horizontal }

    static func axis(of state: RunState) -> Axis {
        switch state.direction ?? state.request.direction {
        case .left, .right: .horizontal
        case .up, .down, .auto: .vertical
        }
    }

    /// The part of the container where a touch reaches its content: its visible part, less the
    /// bars of fixed chrome, tab bars and keyboard drawn over it (`CoverageRule`, the same covers
    /// the tap refuses on). A cover above the band's middle lowers its top; one below raises its
    /// bottom.
    struct ClearBand: Sendable, Hashable {
        var minX: Double, minY: Double, maxX: Double, maxY: Double

        var centreX: Double { (minX + maxX) / 2 }
        var centreY: Double { (minY + maxY) / 2 }

        func holds(_ frame: ScreenRect, axis: Axis) -> Bool {
            switch axis {
            case .vertical: frame.y >= minY - 1 && frame.y + frame.height <= maxY + 1
            case .horizontal: frame.x >= minX - 1 && frame.x + frame.width <= maxX + 1
            }
        }

        func fits(_ frame: ScreenRect, axis: Axis) -> Bool {
            switch axis {
            case .vertical: frame.height <= maxY - minY
            case .horizontal: frame.width <= maxX - minX
            }
        }
    }

    static func clearBand(
        in snapshot: PerceptionSnapshot,
        container: PerceptionElement,
        target: PerceptionElement
    ) -> ClearBand? {
        let viewport = snapshot.geometry.viewportInScreenPoints
        let frame = container.frameInScreenPoints
        var band = ClearBand(
            minX: max(frame.x, viewport.x),
            minY: max(frame.y, viewport.y),
            maxX: min(frame.x + frame.width, viewport.x + viewport.width),
            maxY: min(frame.y + frame.height, viewport.y + viewport.height)
        )
        guard band.maxX > band.minX, band.maxY > band.minY else { return nil }
        let items = ElementQueryResolver.coverageItems(in: snapshot)
        let structure = CoverageRule.Structure(items)
        let targetIndex = snapshot.elements.firstIndex(of: target)
        let targetSurface = targetIndex.flatMap { items[$0].surface }
        for (position, item) in items.enumerated() where item.bar || item.surface != nil {
            guard let box = item.coverFrame, !box.isEmpty, position != targetIndex else { continue }
            // A cover that holds the target (its own bar) or is its own surface (a sibling tab) is
            // not over it.
            if let targetIndex, structure.isAncestor(position, of: targetIndex) { continue }
            if let targetSurface, item.surface == targetSurface { continue }
            let overlapsAcross = box.x < band.maxX && box.x + box.width > band.minX
            let overlapsAlong = box.y < band.maxY && box.y + box.height > band.minY
            guard overlapsAcross, overlapsAlong else { continue }
            if box.y + box.height / 2 < band.centreY {
                band.minY = max(band.minY, box.y + box.height)
            } else {
                band.maxY = min(band.maxY, box.y)
            }
        }
        guard band.maxY > band.minY else { return nil }
        return band
    }

    /// The slow swipe that moves `frame`'s centre to the band's centre along `axis`, travelling at
    /// most `correctionBandFraction` of the band and starting and ending inside it. Nil when the
    /// element already sits at the centre (nothing a swipe can fix).
    static func correction(
        for frame: ScreenRect,
        band: ClearBand,
        axis: Axis,
        viewport: ScreenRect
    ) -> Gesture? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let (centre, target, span) = switch axis {
        case .vertical: (band.centreY, frame.y + frame.height / 2, band.maxY - band.minY)
        case .horizontal: (band.centreX, frame.x + frame.width / 2, band.maxX - band.minX)
        }
        // The content follows the finger: moving the element by `travel` moves the finger by it.
        var travel = centre - target
        guard abs(travel) > correctionSlackPoints else { return nil }
        let limit = span * correctionBandFraction
        travel = max(-limit, min(limit, travel))
        let from = centre - travel / 2
        let to = centre + travel / 2
        let (start, end): ((Double, Double), (Double, Double)) = switch axis {
        case .vertical: ((band.centreX, from), (band.centreX, to))
        case .horizontal: ((from, band.centreY), (to, band.centreY))
        }
        func normalized(_ point: (Double, Double)) -> NormalizedPoint? {
            try? NormalizedPoint(
                x: min(1, max(0, (point.0 - viewport.x) / viewport.width)),
                y: min(1, max(0, (point.1 - viewport.y) / viewport.height))
            )
        }
        guard let startPoint = normalized(start), let endPoint = normalized(end),
              let duration = try? InputDuration(milliseconds: correctionMilliseconds)
        else { return nil }
        return Gesture(from: startPoint, to: endPoint, duration: duration)
    }

    /// Android's own word, when it gave one; otherwise the container may move.
    static func canMove(_ container: PerceptionElement, _ direction: ScrollDirection) -> Bool {
        let flag = direction.isForward ? container.canScrollForward : container.canScrollBackward
        return flag != false
    }

    /// The swipe inside the container's visible part. `down` reveals what is below, so the finger
    /// travels up; `right` reveals what is to the right, so the finger travels left.
    static func gesture(
        in frame: ScreenRect,
        viewport: ScreenRect,
        direction: ScrollDirection,
        fraction: Double,
        centralBand: Bool = false
    ) -> Gesture? {
        let minX = max(frame.x, viewport.x)
        let maxX = min(frame.x + frame.width, viewport.x + viewport.width)
        var minY = max(frame.y, viewport.y)
        var maxY = min(frame.y + frame.height, viewport.y + viewport.height)
        if centralBand {
            // A scroller whose frame spans the whole screen (a virtualized list) has fixed bars
            // over its top and bottom edges; a finger that starts on one scrolls nothing. The
            // central band keeps both ends of the swipe clear of them.
            let height = maxY - minY
            minY += height * centralBandTopInset
            maxY -= height * centralBandBottomInset
        }
        guard maxX > minX, maxY > minY, viewport.width > 0, viewport.height > 0 else { return nil }
        let centreX = (minX + maxX) / 2
        let centreY = (minY + maxY) / 2
        let halfX = (maxX - minX) * fraction / 2
        let halfY = (maxY - minY) * fraction / 2
        let (from, to): ((Double, Double), (Double, Double)) = switch direction {
        case .down, .auto: ((centreX, centreY + halfY), (centreX, centreY - halfY))
        case .up: ((centreX, centreY - halfY), (centreX, centreY + halfY))
        case .right: ((centreX + halfX, centreY), (centreX - halfX, centreY))
        case .left: ((centreX - halfX, centreY), (centreX + halfX, centreY))
        }
        func normalized(_ point: (Double, Double)) -> NormalizedPoint? {
            try? NormalizedPoint(
                x: min(1, max(0, (point.0 - viewport.x) / viewport.width)),
                y: min(1, max(0, (point.1 - viewport.y) / viewport.height))
            )
        }
        guard let start = normalized(from),
              let end = normalized(to),
              let duration = try? InputDuration(milliseconds: swipeMilliseconds)
        else { return nil }
        return Gesture(from: start, to: end, duration: duration)
    }

    /// What the container shows: each descendant's role, texts and frame. A swipe that leaves it
    /// unchanged moved nothing. A container the tree gives no children (some iOS AX lists) is
    /// read through what lies inside its frame instead.
    static func signature(of container: PerceptionElement, in snapshot: PerceptionSnapshot) -> [String] {
        var inside: Set<String> = [container.elementID]
        var lines: [String] = []
        for element in snapshot.elements where element.elementID != container.elementID {
            guard let parent = element.parentElementID, inside.contains(parent) else { continue }
            inside.insert(element.elementID)
            lines.append(line(element))
        }
        if lines.isEmpty {
            let frame = container.frameInScreenPoints
            lines = snapshot.elements
                .filter { $0.elementID != container.elementID && contains(frame, centreOf: $0.frameInScreenPoints) }
                .map(line)
        }
        return lines
    }

    private static func line(_ element: PerceptionElement) -> String {
        let frame = element.frameInScreenPoints
        return [
            element.role.rawValue,
            element.accessibilityIdentifier ?? "",
            element.label ?? "",
            element.value ?? "",
            String(Int(frame.x.rounded())), String(Int(frame.y.rounded())),
            String(Int(frame.width.rounded())), String(Int(frame.height.rounded())),
        ].joined(separator: "\u{1F}")
    }

    private static func contains(_ frame: ScreenRect, centreOf other: ScreenRect) -> Bool {
        let x = other.x + other.width / 2
        let y = other.y + other.height / 2
        return x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height
    }

    private static func visibleArea(_ frame: ScreenRect, _ viewport: ScreenRect) -> Double {
        let width = min(frame.x + frame.width, viewport.x + viewport.width) - max(frame.x, viewport.x)
        let height = min(frame.y + frame.height, viewport.y + viewport.height) - max(frame.y, viewport.y)
        return width > 0 && height > 0 ? width * height : 0
    }
}
