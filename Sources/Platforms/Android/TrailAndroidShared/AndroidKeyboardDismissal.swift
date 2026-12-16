import Foundation
import TrailRuntime

/// How Trail closes the Android keyboard: the system's Back key, which an open keyboard takes for
/// itself without running the field's action (it never submits a form).
///
/// With no keyboard up the same key leaves the screen, so the guest is asked right before it, and
/// only its own "shown" lets the key through. A keyboard that is already leaving still says "shown"
/// until its animation ends, but no longer takes the key: it has to be shown and at rest.
package enum AndroidKeyboardDismissal {
    /// Prints `mInputShown=true` once two looks half a second apart (longer than the keyboard's
    /// animation) find the keyboard shown in the same place; prints nothing when it is not shown, goes
    /// away meanwhile or never rests. Takes about 0.6 s, 2.5 s at most.
    package static let shellScript = """
    look() { \
    dumpsys input_method 2>/dev/null | grep -m 1 -o 'mInputShown=true' && \
    dumpsys window InputMethod 2>/dev/null | grep -E 'touchableRegion=|alpha='; \
    }; \
    before=$(look); \
    for round in 1 2 3 4; do \
    case "$before" in mInputShown=true*) ;; *) break ;; esac; \
    sleep 0.5; \
    now=$(look); \
    if [ "$now" = "$before" ]; then echo 'mInputShown=true'; break; fi; \
    before=$now; \
    done; \
    true
    """

    /// Anything but a clear "shown" counts as not shown.
    package static func isShown(shellOutput: String) -> Bool {
        shellOutput.contains("mInputShown=true")
    }

    package static func backRequest() -> PlatformInputActionRequest {
        PlatformInputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: .physical(.back(bestEffort: false))
        )
    }
}
