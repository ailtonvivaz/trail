/// The Session owns one observation window between gestures. Devices without
/// a bounded, preemptible read stay passive for the entire window.
enum ScreenVideoIdleSampler {
    static func observe(
        _ window: ScreenVideoIdleEvidence.Window,
        context: SessionApplicationContext?, provider: (any ScreenVideoReadinessProviding)?,
        timeline: ScreenVideoTimeline, token: GenerationToken, sequence: UInt64,
        clock: any RuntimeClock, ids: any RuntimeIDGenerator
    ) async {
        let evidence = timeline.idleEvidence
        guard let applicationID = window.applicationID else {
            await listen(window, provider: provider, timeline: timeline, clock: clock)
            return
        }
        guard let context, let foreground = ScreenVideoForeground(await context.snapshot()), !Task.isCancelled,
              evidence.arm(window, foreground: foreground) else {
            evidence.interrupt(window)
            return
        }
        guard let provider else { return }
        do {
            let request = try PerceptionRequest(applicationID: applicationID)
            // No reads while scrolling or tapping in quick succession. Bound the
            // work for a long recording left unattended after its last action.
            var geometry: ScreenGeometry?
            var missedRead = false
            for index in 0..<100 {
                try await clock.sleep(for: .milliseconds(600))
                try Task.checkCancellation()
                guard evidence.observation == window,
                      ScreenVideoForeground(await context.snapshot()) == foreground else { break }
                try Task.checkCancellation()
                let start = clock.now()
                // Check the app itself between complete tree reads. Only a
                // complete, matching tree at each end can authorize an edit.
                if !index.isMultiple(of: 3), let geometry {
                    guard try await provider.checkVideoResponsiveness(
                        applicationID: applicationID, geometry: geometry
                    ), ScreenVideoForeground(await context.snapshot()) == foreground else { break }
                    let end = clock.now()
                    guard end >= start, end - start <= 400_000_000 else { break }
                    evidence.responded(window, at: timeline.offset(end), captured: end)
                    continue
                }
                guard let observation = try await provider.captureVideoReadiness(request) else {
                    // A busy connection can decline a read. Start over once,
                    // never infer readiness through the missing observation.
                    guard !missedRead else { break }
                    missedRead = true
                    geometry = nil
                    evidence.discardObservations(window)
                    continue
                }
                try Task.checkCancellation()
                let after = ScreenVideoForeground(await context.snapshot())
                let end = clock.now()
                guard end >= start, end - start <= 400_000_000,
                      observation.applicationID == window.applicationID, after == foreground else { break }
                let snapshot = try PerceptionSnapshotBuilder.build(
                    observation: observation, request: request, snapshotID: ids.makeID(prefix: "video"),
                    deviceID: token.deviceID, sessionID: token.sessionID, generation: token.ordinal,
                    mutationSequence: sequence, capturedAtMonotonicNanoseconds: end
                )
                try Task.checkCancellation()
                geometry = snapshot.geometry
                evidence.observe(window, foreground: after, snapshot: snapshot, at: timeline.offset(end), latency: end - start)
            }
        } catch is CancellationError where Task.isCancelled {
            return
        } catch {
            RuntimeLog.debug(category: "session", "Video readiness unavailable; cause=\(error: error)")
        }
        evidence.interrupt(window)
    }

    /// Without an app, no tree is read: the recorder only gets fresh pictures, so a still
    /// screen leaves identical ones. The exporter keeps any stretch with sound or activity.
    private static func listen(
        _ window: ScreenVideoIdleEvidence.Window, provider: (any ScreenVideoReadinessProviding)?,
        timeline: ScreenVideoTimeline, clock: any RuntimeClock
    ) async {
        let evidence = timeline.idleEvidence
        guard !Task.isCancelled, evidence.listen(window, at: timeline.offset(clock.now())) else {
            RuntimeLog.debug(category: "session", "Video pause search could not start listening; cancelled=\(Task.isCancelled, privacy: .public)")
            evidence.interrupt(window)
            return
        }
        guard let provider else { return }
        do {
            for _ in 0..<100 {
                try await clock.sleep(for: .milliseconds(600))
                try Task.checkCancellation()
                guard evidence.observation == window else { return }
                await provider.requestVideoFrame()
            }
        } catch is CancellationError where Task.isCancelled {
            return
        } catch {
            RuntimeLog.debug(category: "session", "Video pictures unavailable; cause=\(error: error)")
        }
    }
}
