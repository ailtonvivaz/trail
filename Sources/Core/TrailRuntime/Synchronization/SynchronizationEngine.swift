enum SynchronizationEngine {
    struct ObservationSet: Sendable {
        let semantic: PerceptionSnapshot?
        let visual: VisualObservation?

        init(semantic: PerceptionSnapshot? = nil, visual: VisualObservation? = nil) {
            self.semantic = semantic
            self.visual = visual
        }
    }

    static func observe(
        policy: InputCompletionPolicy,
        baseline: PerceptionSnapshot,
        baselineReference: ObservationReference? = nil,
        deadline: UInt64,
        clock: any RuntimeClock,
        capture: @Sendable @escaping () async throws -> PerceptionSnapshot
    ) async throws -> SynchronizationResult {
        precondition(policy.signal == .semantic)
        return try await observeSignals(
            policy: policy,
            semanticBaseline: baseline,
            semanticBaselineReference: baselineReference,
            visualBaseline: nil,
            visualBaselineReference: nil,
            deadline: deadline,
            clock: clock
        ) {
            ObservationSet(semantic: try await capture())
        }
    }

    static func observeSignals(
        policy: InputCompletionPolicy,
        semanticBaseline: PerceptionSnapshot?,
        semanticBaselineReference: ObservationReference? = nil,
        visualBaseline: VisualObservation?,
        visualBaselineReference: VisualObservationReference? = nil,
        deadline: UInt64,
        clock: any RuntimeClock,
        expectsApplicationToLeave: Bool = false,
        requiresChange: Bool = true,
        capture: @Sendable @escaping () async throws -> ObservationSet
    ) async throws -> SynchronizationResult {
        precondition(policy.mode != .dispatch)
        // `requiresChange: false` is for an explicit settled wait with no caller baseline: the
        // caller did not cause anything, so a screen that is already still is the answer. The
        // quiet window then runs from the start, and any change restarts it.
        precondition(requiresChange || policy.mode == .settled)
        precondition(!policy.signal.includesSemantic || semanticBaseline != nil)
        precondition(!policy.signal.includesVisual || visualBaseline != nil)

        let startedAt = clock.now()
        var observationCount = 0
        // The last transient read failure; reported when the deadline ends the wait.
        var lastReadError: TrailErrorCode?
        var lastSemantic = semanticBaseline
        var lastVisual = visualBaseline
        var firstChangeAt: UInt64?
        // How long the last read took. The read that can end the wait is started that much
        // (less a margin) before the quiet window closes, so it returns as the window closes
        // instead of one whole read later.
        var lastReadNanoseconds: UInt64 = 0
        var semanticStableSince: UInt64? = !requiresChange && policy.signal.includesSemantic
            ? startedAt
            : nil
        var visualStableSince: UInt64? = !requiresChange && policy.signal.includesVisual
            ? startedAt
            : nil

        while true {
            try Task.checkCancellation()
            guard clock.now() < deadline else {
                return result(
                    policy: policy,
                    terminal: .timedOut,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt,
                    finishedAt: clock.now(),
                    lastReadError: lastReadError
                )
            }

            let observation: ObservationSet
            let readStartedAt = clock.now()
            do {
                observation = try await capture()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TrailError
                where error.isAbandonedRunnerRead && clock.now() < deadline
            {
                // The read outlived its own deadline while the Runner keeps finishing it: an app
                // in a screen transition answers every accessibility call slowly. Nothing failed
                // and nothing was torn down; the screen was just too busy to read, which is not
                // quiet. Restart the quiet window and read again (the next read waits its turn
                // behind the late one). The policy deadline still bounds the whole wait.
                RuntimeLog.debug(
                    category: "synchronization",
                    "synchronization_read_abandoned mode=\(policy.mode, privacy: .public) code=\(error.code, privacy: .public)"
                )
                let now = clock.now()
                if semanticStableSince != nil { semanticStableSince = now }
                if visualStableSince != nil { visualStableSince = now }
                continue
            } catch let error as TrailError
                where error.isTransientReadFailure && clock.now() < deadline
            {
                // A screen being read while it transitions (stale accessibility root, Runner
                // restarting, bridge hiccup) fails with a retryable error. A wait exists for
                // an unstable screen, so it keeps polling; the deadline still bounds it and
                // reports the last error. The quiet window restarts: nothing was read.
                RuntimeLog.debug(
                    category: "synchronization",
                    "synchronization_read_transient mode=\(policy.mode, privacy: .public) code=\(error.code, privacy: .public)"
                )
                lastReadError = error.code
                let now = clock.now()
                if semanticStableSince != nil { semanticStableSince = now }
                if visualStableSince != nil { visualStableSince = now }
                let wake = min(deadline, adding(policy.pollIntervalNanoseconds, to: now))
                if wake > now { try await clock.sleep(untilMonotonicNanoseconds: wake) }
                continue
            } catch let error as TrailError
                where error.code == .timeout && clock.now() >= deadline
            {
                return result(
                    policy: policy,
                    terminal: .timedOut,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt,
                    finishedAt: clock.now(),
                    lastReadError: lastReadError
                )
            } catch let error as TrailError
                where error.code == .applicationNotForeground && expectsApplicationToLeave
            {
                // Home and the app switcher exist to take the app out of the foreground: its
                // leaving is the change, and nothing is left in it to settle. Any other action
                // keeps this a failure, since an app that vanishes may have crashed.
                let now = clock.now()
                return result(
                    policy: policy,
                    terminal: policy.mode == .change ? .changed : .settled,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt ?? now,
                    finishedAt: now
                )
            } catch {
                let publicError = (error as? TrailError) ?? TrailError(
                    code: .internal,
                    message: "Synchronization observation failed.",
                    retryable: true,
                    causes: [.internal]
                )
                RuntimeLog.debug(
                    category: "synchronization",
                    "synchronization_observation_failed mode=\(policy.mode, privacy: .public) code=\(publicError.code, privacy: .public)"
                )
                return result(
                    policy: policy,
                    terminal: .failed,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt,
                    finishedAt: clock.now(),
                    failureCode: publicError.code,
                    failureContained: publicError.sparesSession
                )
            }

            let now = clock.now()
            lastReadNanoseconds = duration(from: readStartedAt, to: now)
            guard now < deadline else {
                return result(
                    policy: policy,
                    terminal: .timedOut,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt,
                    finishedAt: now,
                    lastReadError: lastReadError
                )
            }
            observationCount += 1

            let semanticTransition = policy.signal.includesSemantic
                && observation.semantic?.semanticFingerprint != lastSemantic?.semanticFingerprint
            let visualTransition = policy.signal.includesVisual
                && Self.visualChanged(
                    observation.visual,
                    from: lastVisual,
                    threshold: policy.visualDifferenceThresholdPermille
                )
            if semanticTransition, firstChangeAt != nil || !requiresChange,
               let previous = lastSemantic, let current = observation.semantic
            {
                // Why the quiet window restarts: a spring's tail moving an element a
                // point restarts it exactly like a new screen does.
                let shape = SemanticTransitionShape.between(previous, current)
                RuntimeLog.debug(
                    category: "synchronization",
                    "synchronization_semantic_restart structural=\(String(shape.structural), privacy: .private) maxMovePt=\(String(format: "%.1f", shape.maximumDisplacement), privacy: .private) moved=\(String(shape.movedCount), privacy: .private) elements=\(String(current.elements.count), privacy: .private) sinceStartMs=\(String(duration(from: startedAt, to: clock.now()) / 1_000_000), privacy: .private)"
                )
            }
            if let semantic = observation.semantic { lastSemantic = semantic }
            if let visual = observation.visual { lastVisual = visual }

            let semanticChanged = policy.signal.includesSemantic
                && lastSemantic?.semanticFingerprint != semanticBaseline?.semanticFingerprint
            let visualChanged = policy.signal.includesVisual
                && Self.visualChanged(
                    lastVisual,
                    from: visualBaseline,
                    threshold: policy.visualDifferenceThresholdPermille
                )
            let changedNow = semanticChanged || visualChanged

            if changedNow, firstChangeAt == nil {
                firstChangeAt = now
                if policy.signal.includesSemantic { semanticStableSince = now }
                if policy.signal.includesVisual { visualStableSince = now }
            } else if firstChangeAt != nil || !requiresChange {
                if policy.signal.includesSemantic {
                    semanticStableSince = semanticTransition ? now : (semanticStableSince ?? now)
                }
                if policy.signal.includesVisual {
                    visualStableSince = visualTransition ? now : (visualStableSince ?? now)
                }
            }

            if changedNow, policy.mode == .change {
                return result(
                    policy: policy,
                    terminal: .changed,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt,
                    finishedAt: now
                )
            }

            // A screen still arriving (loading, blank, two screens in a push) is not settled,
            // however still it holds: its quiet window starts once it reads `ready` (J9, B1). The
            // ceiling stays the policy's timeout, which then answers `timedOut` with that screen.
            if policy.signal.includesSemantic,
               firstChangeAt != nil || !requiresChange,
               let readiness = lastSemantic?.readiness, readiness != .ready
            {
                semanticStableSince = now
            }
            let semanticQuiet = !policy.signal.includesSemantic || semanticStableSince.map {
                duration(from: $0, to: now) >= policy.quietWindowNanoseconds
            } == true
            let visualQuiet = !policy.signal.includesVisual || visualStableSince.map {
                duration(from: $0, to: now) >= policy.quietWindowNanoseconds
            } == true
            if firstChangeAt != nil || !requiresChange, semanticQuiet, visualQuiet {
                return result(
                    policy: policy,
                    terminal: .settled,
                    semanticBaseline: semanticBaseline,
                    semanticBaselineReference: semanticBaselineReference,
                    visualBaseline: visualBaseline,
                    visualBaselineReference: visualBaselineReference,
                    terminalSemantic: lastSemantic,
                    terminalVisual: lastVisual,
                    observationCount: observationCount,
                    startedAt: startedAt,
                    firstChangeAt: firstChangeAt,
                    finishedAt: now
                )
            }

            let nextPoll = adding(policy.pollIntervalNanoseconds, to: now)
            // A read is judged when it returns, so the one that may close the quiet window
            // starts early by most of what the last read took (measured: a read that
            // started as the window closed ended the wait one read, ~150 ms, late).
            let readLead = lastReadNanoseconds / 5 * 4
            let semanticQuietDeadline = semanticStableSince.map {
                adding(policy.quietWindowNanoseconds, to: $0)
            }.flatMap { $0 > now ? $0 : nil } ?? UInt64.max
            let visualQuietDeadline = visualStableSince.map {
                adding(policy.quietWindowNanoseconds, to: $0)
            }.flatMap { $0 > now ? $0 : nil } ?? UInt64.max
            let quietDeadline = min(semanticQuietDeadline, visualQuietDeadline)
            let leadStart = quietDeadline > readLead ? quietDeadline - readLead : 0
            // The early read already ran and came back before the window closed (a faster read
            // than the last): the next one waits for the window itself, never back to back.
            let closingRead = quietDeadline == UInt64.max
                ? UInt64.max
                : (leadStart > now ? leadStart : quietDeadline)
            let wake = min(deadline, nextPoll, closingRead)
            guard wake > now else { continue }
            try await clock.sleep(untilMonotonicNanoseconds: wake)
        }
    }

    private static func visualChanged(
        _ current: VisualObservation?,
        from baseline: VisualObservation?,
        threshold: UInt16
    ) -> Bool {
        guard let current, let baseline else { return false }
        return current.differencePermille(from: baseline) >= threshold
    }

    private static func result(
        policy: InputCompletionPolicy,
        terminal: SynchronizationTerminal,
        semanticBaseline: PerceptionSnapshot?,
        semanticBaselineReference: ObservationReference?,
        visualBaseline: VisualObservation?,
        visualBaselineReference: VisualObservationReference?,
        terminalSemantic: PerceptionSnapshot?,
        terminalVisual: VisualObservation?,
        observationCount: Int,
        startedAt: UInt64,
        firstChangeAt: UInt64?,
        finishedAt: UInt64,
        failureCode: TrailErrorCode? = nil,
        failureContained: Bool = false,
        lastReadError: TrailErrorCode? = nil
    ) -> SynchronizationResult {
        SynchronizationResult(
            mode: policy.mode,
            signal: policy.signal,
            terminal: terminal,
            changed: firstChangeAt != nil,
            observationCount: observationCount,
            baseline: semanticBaselineReference ?? semanticBaseline?.reference,
            terminalSnapshot: terminalSemantic,
            visualBaseline: visualBaselineReference ?? visualBaseline?.reference,
            terminalVisualObservation: terminalVisual,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: firstChangeAt.map {
                    duration(from: startedAt, to: $0)
                },
                // Without a change (a settled wait with no baseline) the quiet ran from the start.
                settleNanoseconds: terminal == .settled
                    ? duration(from: firstChangeAt ?? startedAt, to: finishedAt)
                    : nil,
                totalNanoseconds: duration(from: startedAt, to: finishedAt)
            ),
            // A deadline reached after only transient read failures reports the last one: the
            // wait ended for time, the screen never became readable. It spares the Session.
            failureCode: failureCode ?? lastReadError,
            failureContained: failureCode == nil ? lastReadError != nil : failureContained
        )
    }

    private static func duration(from start: UInt64, to end: UInt64) -> UInt64 {
        end >= start ? end - start : 0
    }

    private static func adding(_ duration: UInt64, to instant: UInt64) -> UInt64 {
        let result = instant.addingReportingOverflow(duration)
        return result.overflow ? UInt64.max : result.partialValue
    }
}
