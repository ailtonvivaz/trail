import Foundation
import TrailIOSAccessibility
import TrailRuntime

/// `type` into a named field on the accessibility path. Keys have no destination: they reach
/// whatever holds focus when each one arrives. So no key is sent until the object holding focus is
/// the same object the target resolved to.
///
/// - A field that already holds focus is not tapped (a tap there opens the edit menu, which eats
///   the first key) and its caret stays where it is: the text goes in at the current selection.
/// - A field without focus is tapped; once focus has arrived, the caret moves to the end of its
///   text, so the text is appended.
///
/// Focus that moves while the keys are being sent (a field that advances after N characters) is
/// not detected here; the Runtime's read of the field after the action shows what it holds.
enum IOSDirectedTyping {
    /// Command + Down Arrow: the end of the text, in single-line and multiline fields alike.
    static let caretToEnd = PhysicalInputAction.pressKey(.arrowDown, modifiers: [.command])

    /// Returns the touches it drew. Throws `IOSFieldEditor.unidentified` before any key is sent when
    /// focus never reaches the field; an error once the first key may have gone out is an unknown
    /// outcome.
    static func perform(
        _ text: String,
        into identity: IOSSimulatorFieldIdentity,
        focused: () async throws -> IOSSimulatorFieldIdentity?,
        focus: () async throws -> [PerformedTouch],
        send: (PhysicalInputAction) async throws -> Void,
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        deadlineNanoseconds: UInt64 = IOSAccessibilityFocus.deadlineNanoseconds,
        pollNanoseconds: UInt64 = IOSAccessibilityFocus.pollNanoseconds,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> [PerformedTouch] {
        var touches: [PerformedTouch] = []
        if try await focused() != identity {
            touches = try await focus()
            let waiting = now()
            while true {
                try Task.checkCancellation()
                do {
                    if try await focused() == identity { break }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // The tree goes stale while the keyboard comes up. No key has gone out yet,
                    // so a failed read only means focus is not proven.
                    IOSSimulatorLog.runtime.debug("Focus read after the tap failed; reading again. error=\(error: error)")
                }
                guard now() - waiting < deadlineNanoseconds else { throw IOSFieldEditor.unidentified }
                try await sleep(pollNanoseconds)
            }
            try await send(caretToEnd)
        }
        guard !text.isEmpty else { return touches }
        do {
            try await send(.typeFocused(text: text))
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
        return touches
    }
}
