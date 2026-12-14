import Foundation

/// How Trail waits for a simulator's VoiceOver to come up after turning it on.
///
/// Measured on iOS 27.2: the VoiceOver server answers 1.3–20 s after the setting flips, longer
/// on a loaded Mac, and a status read takes ~1.6 s while the server is not up yet. VoiceOver also
/// turns itself back off when it starts while the previous one is still going down, and a server
/// that answers right after the toggle can be that previous one, about to vanish. So VoiceOver is
/// turned on once and given one deadline: it is up when its server keeps answering for `hold`; a
/// setting read off twice in a row fell back off and is turned on again (never off first; one read
/// can lag the toggle); a server that answered and went away, or a helper that says it is stale,
/// leaves the helper tied to a dead VoiceOver, so the helper is replaced.
struct IOSSimulatorVoiceOverStart {
    struct Status: Equatable {
        var enabled: Bool
        /// The server answered through the helper.
        var server: Bool
        /// The helper's connection belongs to a VoiceOver that has gone away.
        var stale: Bool
    }

    struct Actions {
        var enable: () async throws -> Void
        var restartHelper: () async -> Void
        var status: () async throws -> Status
        var sleep: (Duration) async throws -> Void
        var now: () -> ContinuousClock.Instant
    }

    /// The whole wait, from the toggle to a server that holds.
    var deadline: Duration = .seconds(30)
    /// How long the server must keep answering to count as up.
    var hold: Duration = .milliseconds(1_500)
    /// How long a VoiceOver that turned itself back off is left to finish going down before it is
    /// turned on again.
    var settle: Duration = .seconds(3)
    var pollInterval: Duration = .milliseconds(100)

    /// What a start ended with, for the debug log.
    struct Outcome: Equatable {
        var started: Bool
        var reads: Int
        var reenabled: Int
        var helperRestarts: Int
        var last: Status?
    }

    func run(_ actions: Actions, isolation: isolated (any Actor)? = #isolation) async throws -> Outcome {
        let end = actions.now() + deadline
        var outcome = Outcome(started: false, reads: 0, reenabled: 0, helperRestarts: 0, last: nil)
        try await actions.enable()
        // The helper's server connection is from before this VoiceOver started: always a fresh one.
        await actions.restartHelper()
        var answeringSince: ContinuousClock.Instant?
        var offReads = 0
        while actions.now() < end {
            try Task.checkCancellation()
            let status = try await actions.status()
            outcome.reads += 1
            outcome.last = status
            if !status.enabled {
                answeringSince = nil
                offReads += 1
                guard offReads >= 2 else {
                    try await actions.sleep(pollInterval)
                    continue
                }
                // It turned itself back off: once it is down, turning it on again is enough.
                offReads = 0
                try await actions.sleep(settle)
                try await actions.enable()
                await actions.restartHelper()
                outcome.reenabled += 1
                outcome.helperRestarts += 1
                continue
            }
            offReads = 0
            if status.server {
                let since = answeringSince ?? actions.now()
                answeringSince = since
                if actions.now() - since >= hold {
                    outcome.started = true
                    return outcome
                }
            } else if answeringSince != nil || status.stale {
                // The VoiceOver that answered went away; this helper stays tied to it.
                answeringSince = nil
                await actions.restartHelper()
                outcome.helperRestarts += 1
                continue
            }
            try await actions.sleep(pollInterval)
        }
        return outcome
    }
}
