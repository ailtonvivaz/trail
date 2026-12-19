extension SynchronizationEngine {
    /// One read of the element, and the Perception snapshot it came from when it came from one.
    struct ElementRead: Sendable {
        let sighting: ElementSighting
        let snapshot: PerceptionSnapshot?

        /// The omitted part of the tree could contain the requested match, even if all the
        /// candidates we did see were offscreen.
        var inconclusiveMiss: Bool {
            guard let snapshot,
                  snapshot.truncated || snapshot.omittedElementCount > 0 || snapshot.projection != .canonical
            else { return false }
            return sighting.selection == .notFound || sighting.onScreenCandidateCount == 0
        }
    }

    struct ElementWaitRun: Sendable {
        let terminal: SynchronizationTerminal
        /// Absent only when no read completed before the deadline or a failure.
        let outcome: ElementWaitOutcome?
        let lastSnapshot: PerceptionSnapshot?
        let observationCount: Int
        /// The element's state changed at least once during the wait.
        let stateChanged: Bool
        let totalNanoseconds: UInt64
        let failureCode: TrailErrorCode?
        let failureContained: Bool
        /// A deadline reached after read failures reports the last transient one.
        let lastReadError: TrailErrorCode?
    }

    /// The element wait (D7): reads the queried element until the condition holds, the deadline
    /// passes, or a read fails. Same clock, deadline, polling and failure rules as
    /// `observeSignals`, with an element condition in place of a fingerprint comparison.
    ///
    /// Ambiguity ends the wait at once for every condition but `disappears`: the tap would refuse
    /// the same query, and waiting does not make a query less ambiguous.
    static func observeElement(
        condition: ElementWaitCondition,
        policy: InputCompletionPolicy,
        deadline: UInt64,
        clock: any RuntimeClock,
        read: @Sendable @escaping () async throws -> ElementRead,
        probeCoverage: @Sendable @escaping (GroundedElement) async throws -> ElementCoverage?
    ) async throws -> ElementWaitRun {
        let startedAt = clock.now()
        var observationCount = 0
        var outcome: ElementWaitOutcome?
        var lastSnapshot: PerceptionSnapshot?
        var previousFrame: ScreenRect?
        var firstState: ElementWaitState?
        var stateChanged = false
        var lastReadError: TrailErrorCode?

        func finish(
            _ terminal: SynchronizationTerminal,
            at finishedAt: UInt64,
            failure: TrailError? = nil
        ) -> ElementWaitRun {
            ElementWaitRun(
                terminal: terminal,
                outcome: outcome,
                lastSnapshot: lastSnapshot,
                observationCount: observationCount,
                stateChanged: stateChanged,
                totalNanoseconds: finishedAt >= startedAt ? finishedAt - startedAt : 0,
                failureCode: failure?.code,
                failureContained: failure?.sparesSession ?? false,
                lastReadError: failure == nil && terminal == .timedOut ? lastReadError : nil
            )
        }

        while true {
            try Task.checkCancellation()
            guard clock.now() < deadline else {
                return finish(.timedOut, at: clock.now())
            }

            let current: ElementRead
            do {
                current = try await read()
                if current.inconclusiveMiss {
                    lastSnapshot = current.snapshot
                    throw TrailError(
                        code: .capabilityUnavailable,
                        message: "An incomplete screen read cannot rule out a matching element.",
                        retryable: true
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TrailError
                where error.code == .timeout && clock.now() >= deadline
            {
                lastReadError = error.code
                return finish(.timedOut, at: clock.now())
            } catch let error as TrailError where error.isAbandonedRunnerRead {
                lastReadError = error.code
                previousFrame = nil
                // The read outlived its own deadline but the Runner is still finishing it (a
                // screen in transition answers slowly): nothing failed, the screen is just not
                // readable yet. The next read waits its turn behind the late one.
                RuntimeLog.debug(
                    category: "synchronization",
                    "element_wait_read_abandoned until=\(condition.until, privacy: .public) code=\(error.code, privacy: .public)"
                )
                continue
            } catch let error as TrailError where error.isTransientReadFailure {
                // Retryable read failure (stale accessibility root right after a launch, Runner
                // restarting, bridge hiccup): the screen is not readable yet, which is what
                // this wait waits through. Poll again until the deadline, which reports the
                // last error.
                RuntimeLog.debug(
                    category: "synchronization",
                    "element_wait_read_transient until=\(condition.until, privacy: .public) code=\(error.code, privacy: .public)"
                )
                lastReadError = error.code
                previousFrame = nil
                let now = clock.now()
                let nextPoll = now.addingReportingOverflow(policy.pollIntervalNanoseconds)
                let wake = min(deadline, nextPoll.overflow ? UInt64.max : nextPoll.partialValue)
                if wake > now { try await clock.sleep(untilMonotonicNanoseconds: wake) }
                continue
            } catch let error as TrailError where error.code == .observationStale {
                lastReadError = error.code
                previousFrame = nil
                // A mutation (someone's tap) ran during the read: the read says nothing about
                // the element, and the screen changing is what this wait waits through. Read
                // again at the next poll.
                RuntimeLog.debug(
                    category: "synchronization",
                    "element_wait_read_stale until=\(condition.until, privacy: .public) reason=\(error.details.first { $0.key == "reason" }?.value ?? "unknown", privacy: .private)"
                )
                let now = clock.now()
                let nextPoll = now.addingReportingOverflow(policy.pollIntervalNanoseconds)
                let wake = min(deadline, nextPoll.overflow ? UInt64.max : nextPoll.partialValue)
                if wake > now { try await clock.sleep(untilMonotonicNanoseconds: wake) }
                continue
            } catch {
                let publicError = (error as? TrailError) ?? TrailError(
                    code: .internal,
                    message: "Element wait observation failed.",
                    retryable: true,
                    causes: [.internal]
                )
                return finish(.failed, at: clock.now(), failure: publicError)
            }

            // A read that started in time and came back late still counts: on a loaded device one read
            // can take longer than the rest of the wait, and it is the freshest answer there is. No
            // other read starts after it (the loop's guard).
            observationCount += 1
            lastReadError = nil
            if let snapshot = current.snapshot { lastSnapshot = snapshot }

            let sighting = current.sighting
            var verdict = ElementWaitEvaluator.evaluate(
                sighting,
                condition: condition,
                previousFrame: previousFrame
            )
            if verdict.state == .moving, previousFrame == nil {
                // One sighting has nothing to be compared with: the element is there, not yet proven
                // steady, and nothing says it moves.
                verdict = .init(state: .present, satisfied: false, needsCoverage: false, textMatchedBy: nil)
            }
            previousFrame = sighting.element.flatMap { $0.onScreen ? $0.frameInScreenPoints : nil }

            var coveredBy: String?
            if verdict.needsCoverage, let cause = sighting.treeCoveredBy {
                // The tap's own tree rule already refuses: something that acts is drawn on top.
                (verdict, coveredBy) = ElementWaitEvaluator.applying(.covered(cause: cause), to: verdict)
            } else if verdict.needsCoverage, let grounding = sighting.grounding {
                do {
                    let coverage = try await probeCoverage(grounding)
                    if coverage == nil {
                        RuntimeLog.debug(
                            category: "synchronization",
                            "element_wait_coverage_unknown until=\(condition.until, privacy: .public) reason=surface_cannot_hit_test"
                        )
                    }
                    (verdict, coveredBy) = ElementWaitEvaluator.applying(coverage, to: verdict)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Best effort: an unanswered probe is not proof that something covers the
                    // element. Logged so a wrong `actionable` is traceable.
                    RuntimeLog.debug(
                        category: "synchronization",
                        "element_wait_coverage_failed until=\(condition.until, privacy: .public) error=\((error as? TrailError)?.code.rawValue ?? String(describing: type(of: error)), privacy: .private)"
                    )
                }
            }

            outcome = ElementWaitOutcome(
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
            if let firstState {
                if verdict.state != firstState { stateChanged = true }
            } else {
                firstState = verdict.state
            }

            let now = clock.now()
            if verdict.satisfied {
                return finish(.satisfied, at: now)
            }
            if verdict.state == .ambiguous {
                let error = sighting.matchedBy == .tolerant
                    ? ElementTextMatching.ambiguousTolerantMatch(candidateCount: sighting.candidateCount)
                    : TrailError(
                        code: .targetAmbiguous,
                        message: "The element query matched more than one live element.",
                        details: [.init(key: "candidateCount", value: String(sighting.candidateCount))]
                    )
                return finish(.failed, at: now, failure: error)
            }

            let nextPoll = now.addingReportingOverflow(policy.pollIntervalNanoseconds)
            let wake = min(deadline, nextPoll.overflow ? UInt64.max : nextPoll.partialValue)
            guard wake > now else { continue }
            try await clock.sleep(untilMonotonicNanoseconds: wake)
        }
    }
}
