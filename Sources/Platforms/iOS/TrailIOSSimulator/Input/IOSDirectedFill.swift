import Foundation
import TrailIOSAccessibility
import TrailRuntime

/// `fill` into a named field on the accessibility path: the value is replaced only once the
/// object holding focus is the object the target resolved to.
///
/// A field that already holds focus is not tapped: a tap there opens the edit menu (Paste,
/// Select, AutoFill), which stays on screen over the content after the value is replaced.
enum IOSDirectedFill {
    /// Returns the touches it drew. Throws `IOSFieldEditor.unidentified` with the last reason focus
    /// was not proven when it never reaches the field; nothing was written then.
    static func perform(
        into identity: IOSSimulatorFieldIdentity,
        focused: () async throws -> Result<IOSSimulatorFieldIdentity, IOSFocusMiss>,
        focus: () async throws -> [PerformedTouch],
        replace: () async throws -> IOSFocusMiss?,
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        deadlineNanoseconds: UInt64 = IOSAccessibilityFocus.deadlineNanoseconds,
        pollNanoseconds: UInt64 = IOSAccessibilityFocus.pollNanoseconds,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> [PerformedTouch] {
        var touches: [PerformedTouch] = []
        // A read that fails says nothing either way, so the field is tapped, as one without focus.
        let holdsFocus: Bool
        do {
            holdsFocus = try await focused() == .success(identity)
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            IOSSimulatorLog.runtime.debug("Focus read before the fill tap failed; tapping. error=\(error: error)")
            holdsFocus = false
        }
        if !holdsFocus {
            touches = try await focus()
        }
        let waiting = now()
        var miss: IOSFocusMiss?
        while true {
            try Task.checkCancellation()
            do {
                miss = try await replace()
                if miss == nil { return touches }
            } catch let error as TrailError where error.code == .capabilityUnavailable {
                // The tree goes stale while the keyboard comes up. A failed read happens before
                // the setter (any error after it is an uncertain outcome), so focus is only not
                // proven yet.
                IOSSimulatorLog.runtime.debug("Focus read before the fill failed; reading again. error=\(error: error)")
            }
            guard now() - waiting < deadlineNanoseconds else { throw IOSFieldEditor.unidentified(miss) }
            try await sleep(pollNanoseconds)
        }
    }

}
