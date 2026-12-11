import Foundation

/// A narrow platform capability for the element wait (D7), borrowed through
/// `DeviceSessionAccess.withPlatformConnection` like any other native seam. The
/// element itself is read on Perception with the tap's resolver; this only answers the platform
/// hit-test the tap also asks. A connection that does not conform leaves "covered" to the tree.
package protocol ElementObservationConnection: Sendable {
    /// What answers a hit-test at the element's activation point. `nil` when this surface
    /// cannot tell; never a guess.
    func elementCoverage(of grounding: GroundedElement) async throws -> ElementCoverage?
}

extension ElementSighting {
    /// The queried element in a Perception snapshot, chosen by `ElementQueryResolver` — the
    /// resolver that grounds element input on this tree.
    static func perception(_ query: ElementQuery, in snapshot: PerceptionSnapshot) -> ElementSighting {
        let viewport = snapshot.geometry.viewportInScreenPoints
        let (candidates, _) = ElementQueryResolver.candidates(for: query, in: snapshot)
        let onScreen = candidates.filter {
            ElementWaitEvaluator.meetsViewport($0.frameInScreenPoints, viewport)
        }.count
        switch ElementQueryResolver.select(query, in: snapshot) {
        case let .notFound(candidateCount):
            return ElementSighting(
                selection: .notFound,
                matchedBy: nil,
                onScreenCandidateCount: onScreen,
                // Same condition as the tap: nothing matched at all (an index past the matches is
                // a plain miss).
                systemOverlayOwner: candidateCount == 0
                    ? ElementQueryResolver.systemOverlayOwner(in: snapshot)
                    : nil
            )
        case let .ambiguous(count, matchedBy):
            return ElementSighting(
                selection: .ambiguous(candidateCount: count),
                matchedBy: matchedBy,
                onScreenCandidateCount: onScreen
            )
        case let .found(selected, count, matchedBy):
            let (element, coveredBy, forwardedPoint) = ElementQueryResolver.treeCoverage(of: selected, in: snapshot)
            let frame = element.frameInScreenPoints
            let visible = ElementWaitEvaluator.meetsViewport(frame, viewport)
            return ElementSighting(
                selection: .found(
                    ElementWaitElement(
                        accessibilityIdentifier: element.accessibilityIdentifier,
                        label: element.label,
                        title: element.title,
                        value: element.value,
                        role: element.role,
                        frameInScreenPoints: frame,
                        enabled: element.enabled,
                        onScreen: visible,
                        activationPoint: visible
                            ? ElementWaitEvaluator.normalizedPoint(forwardedPoint, orCentreOf: frame, in: viewport)
                            : nil
                    ),
                    candidateCount: count
                ),
                matchedBy: matchedBy,
                onScreenCandidateCount: onScreen,
                grounding: ElementQueryResolver.grounding(
                    for: element,
                    in: snapshot,
                    forwardingFrom: selected,
                    at: forwardedPoint
                ),
                treeCoveredBy: coveredBy
            )
        }
    }
}

extension DeviceSessionAccess {
    /// `wait element` (D7): one implementation for CLI, MCP and Desktop. Reads the element on
    /// Perception with the tap's resolver, through the synchronization engine's element loop.
    func waitForElement(
        _ request: SynchronizationWaitRequest,
        condition: ElementWaitCondition
    ) async throws -> SynchronizationResult {
        guard let applicationID = request.applicationID else {
            throw TrailError(
                code: .invalidArgument,
                message: "An element wait requires an application identifier."
            )
        }
        let clock = runtimeClock
        let deadline = runtimeDeadline(after: request.policy.timeoutNanoseconds, clock: clock)
        let perceptionRequest = try PerceptionRequest(applicationID: applicationID)
        let access = self

        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: request.policy,
            deadline: deadline,
            clock: clock,
            read: {
                let snapshot = try await access.capturePerceptionSnapshot(perceptionRequest)
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { grounding in
                try await access.platformElementCoverage(of: grounding)
            }
        )

        return SynchronizationResult(
            mode: .element,
            signal: .semantic,
            terminal: run.terminal,
            changed: run.stateChanged,
            observationCount: run.observationCount,
            terminalSnapshot: run.lastSnapshot,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: nil,
                settleNanoseconds: nil,
                totalNanoseconds: run.totalNanoseconds
            ),
            failureCode: run.failureCode ?? run.lastReadError,
            failureContained: run.failureCode == nil ? run.lastReadError != nil : run.failureContained,
            element: run.outcome
        )
    }

    private func platformElementCoverage(of grounding: GroundedElement) async throws -> ElementCoverage? {
        do {
            return try await withPlatformConnection(as: (any ElementObservationConnection).self) {
                try await $0.elementCoverage(of: grounding)
            }
        } catch let error as TrailError where error.isMissingPlatformConnection {
            RuntimeLog.debug(
                category: "synchronization",
                "element_wait_coverage_unknown reason=no_platform_hit_test"
            )
            return nil
        }
    }
}

extension TrailError {
    /// The Session connection does not implement the borrowed platform capability (the error
    /// `withPlatformConnection` raises before running anything).
    var isMissingPlatformConnection: Bool {
        code == .capabilityUnavailable
            && details.contains { $0.key == "capability" && $0.value == "platformConnection" }
    }
}
