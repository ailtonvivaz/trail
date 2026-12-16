import Foundation

/// An input connection that can close the device's on-screen keyboard and do nothing else.
///
/// Android only: there the system's Back key closes the keyboard without submitting the form. A
/// platform without such a key does not conform, and an element under its keyboard is refused.
package protocol KeyboardDismissingInput: Sendable {
    /// Asks the device to close its keyboard, at most once, and only while the device itself says one
    /// is up: the same key leaves the screen when none is. Answers whether it asked.
    func dismissKeyboard() async throws -> Bool
}

/// Grounds an element action whose target the on-screen keyboard covers: closes the keyboard, reads
/// the screen until it rests, and resolves the same query again on that screen. Nothing is sent to the
/// element here, so the action that follows is the only one.
///
/// Whether the keyboard covers the target is `CoverageRule`'s answer, as for every other refusal.
struct KeyboardDismissal: Sendable {
    /// How long the keyboard has to leave and the screen to rest: the keyboard closes with an
    /// animation, and the app may lay itself out again after it.
    static let timeoutNanoseconds: UInt64 = 3_000_000_000
    static let pollIntervalNanoseconds: UInt64 = 100_000_000

    let input: any KeyboardDismissingInput
    /// The action's own deadline; closing the keyboard is part of the action.
    let deadline: UInt64
    let clock: any RuntimeClock
    /// Runs right before the keyboard is asked to close: the application must still be in front.
    let willDismiss: @Sendable () async throws -> Void
    let capture: @Sendable () async throws -> PerceptionSnapshot

    /// What `resolve` answers for `snapshot`, or for the screen without the keyboard when the keyboard
    /// is what refused it, with the snapshot it was answered on.
    func ground<Grounded: Sendable>(
        in snapshot: PerceptionSnapshot,
        _ resolve: @Sendable (PerceptionSnapshot) throws -> Grounded
    ) async throws -> (grounded: Grounded, snapshot: PerceptionSnapshot) {
        do {
            return (try resolve(snapshot), snapshot)
        } catch let error as TrailError where Self.isCoveredByKeyboard(error, in: snapshot) {
            try await willDismiss()
            let asked = try await input.dismissKeyboard()
            RuntimeLog.debug(
                category: "input",
                "keyboard_over_target dismissal_sent=\(asked, privacy: .public) snapshotId=\(snapshot.snapshotID, privacy: .id)"
            )
        }
        let uncovered = try await restingScreen()
        do {
            return (try resolve(uncovered), uncovered)
        } catch let error as TrailError where Self.isCoveredByKeyboard(error, in: uncovered) {
            throw Self.keyboardStayed(error)
        }
    }

    /// The first screen without the keyboard that two reads in a row agree on, or the last one read
    /// when the time is over.
    private func restingScreen() async throws -> PerceptionSnapshot {
        let (end, overflow) = clock.now().addingReportingOverflow(Self.timeoutNanoseconds)
        let limit = min(deadline, overflow ? UInt64.max : end)
        var last: PerceptionSnapshot?
        while true {
            let now: UInt64
            do {
                let current = try await capture()
                let rests = last?.semanticFingerprint == current.semanticFingerprint
                last = current
                if rests, AgentPerceptionProjector.keyboardVisible(in: current) != true { return current }
                now = clock.now()
            } catch let error as TrailError where error.isTransientReadFailure && clock.now() < limit {
                // The window list changes while the keyboard leaves: not readable yet, read again.
                RuntimeLog.debug(
                    category: "input",
                    "keyboard_dismissal_read_transient code=\(error.code, privacy: .public)"
                )
                now = clock.now()
            }
            if now >= limit, let last { return last }
            let (next, nextOverflow) = now.addingReportingOverflow(Self.pollIntervalNanoseconds)
            try await clock.sleep(untilMonotonicNanoseconds: max(now, min(limit, nextOverflow ? UInt64.max : next)))
        }
    }

    /// Whether `error` refuses the target because the system keyboard in `snapshot` is over it.
    static func isCoveredByKeyboard(_ error: TrailError, in snapshot: PerceptionSnapshot) -> Bool {
        guard error.code == .targetNotActionable,
              error.details.contains(.init(key: "reason", value: TapRefusalReason.covered)),
              let cover = error.details.first(where: { $0.key == "coveringElementId" })?.value
        else { return false }
        return AgentPerceptionProjector.systemKeyboardElementIDs(in: snapshot.elements).contains(cover)
    }

    private static func keyboardStayed(_ refusal: TrailError) -> TrailError {
        TrailError(
            code: refusal.code,
            message: """
            The keyboard covers the element and Trail could not close it, so nothing was sent to the \
            element. Close the keyboard with the app's own control, or scroll the element above it, then \
            ask again.
            """,
            details: refusal.details
        )
    }
}
