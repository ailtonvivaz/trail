import Foundation
import Testing
@testable import TrailDesktop

@Suite("Biometric notice presentation")
struct BiometricOverlayPresentationTests {
    @Test("Epoch changes, responses, inactive prompts, and cancellation reject stale UI")
    func presentationLifecycle() {
        let target = DesktopBiometricsTarget(deviceID: "ios:device")
        let firstEpoch = DesktopBiometricsEpoch(target: target, revision: 1)
        let nextEpoch = DesktopBiometricsEpoch(target: target, revision: 2)
        let firstPrompt = prompt(target: target, sessionID: "session-1", generation: 3)
        let nextPrompt = prompt(target: target, sessionID: "session-2", generation: 4)
        var presentation = BiometricOverlayPresentation()

        presentation.beginEpoch(firstEpoch, existingResponseCorrelationID: nil)
        presentation.observePrompt(firstPrompt, epoch: firstEpoch)
        #expect(presentation.visiblePrompt == firstPrompt)

        presentation.beginEpoch(nextEpoch, existingResponseCorrelationID: "old-receipt")
        #expect(presentation.visiblePrompt == nil)
        presentation.observePrompt(firstPrompt, epoch: firstEpoch)
        #expect(presentation.visiblePrompt == nil)

        presentation.observePrompt(nextPrompt, epoch: nextEpoch)
        #expect(presentation.visiblePrompt == nextPrompt)
        presentation.observePrompt(firstPrompt, epoch: firstEpoch)
        #expect(presentation.visiblePrompt == nextPrompt)
        presentation.observeResponse(
            response(
                target: target,
                sessionID: "session-1",
                generation: 3,
                correlationID: "stale-receipt"
            ),
            epoch: firstEpoch,
            reoffersAfterNonMatch: false
        )
        #expect(presentation.visiblePrompt == nextPrompt)

        presentation.observeResponse(
            response(
                target: target,
                sessionID: "session-2",
                generation: 4,
                correlationID: "current-receipt"
            ),
            epoch: nextEpoch,
            reoffersAfterNonMatch: false
        )
        #expect(presentation.visiblePrompt == nil)

        let repeatedPrompt = prompt(
            target: target,
            sessionID: "session-2",
            generation: 4,
            correlationID: "poll-after-response"
        )
        presentation.observePrompt(repeatedPrompt, epoch: nextEpoch)
        #expect(presentation.visiblePrompt == nil)

        presentation.observePrompt(
            prompt(
                target: target,
                sessionID: "session-2",
                generation: 4,
                active: false,
                correlationID: "inactive"
            ),
            epoch: nextEpoch
        )
        presentation.observePrompt(repeatedPrompt, epoch: nextEpoch)
        #expect(presentation.visiblePrompt == repeatedPrompt)

        presentation.cancel()
        presentation.observePrompt(repeatedPrompt, epoch: nextEpoch)
        #expect(presentation.epoch == nil)
        #expect(presentation.visiblePrompt == nil)
    }

    @Test("A prompt hidden from the mirror is offered again after a non-match, until it closes")
    func nonMatchReoffersHiddenPrompt() {
        let target = DesktopBiometricsTarget(deviceID: "android:device")
        let epoch = DesktopBiometricsEpoch(target: target, revision: 1)
        let waiting = prompt(target: target, sessionID: "session-1", generation: 1)
        var presentation = BiometricOverlayPresentation()
        presentation.beginEpoch(epoch, existingResponseCorrelationID: nil)
        presentation.observePrompt(waiting, epoch: epoch)
        #expect(presentation.lastAttemptRejected == false)

        // Android keeps the same prompt open: "not recognized, try again".
        presentation.observeResponse(
            response(target: target, sessionID: "session-1", generation: 1, outcome: .nonMatch, correlationID: "deny-1"),
            epoch: epoch,
            reoffersAfterNonMatch: true
        )
        #expect(presentation.visiblePrompt == waiting)
        #expect(presentation.lastAttemptRejected)
        presentation.observePrompt(
            prompt(target: target, sessionID: "session-1", generation: 1, correlationID: "poll-after-deny"),
            epoch: epoch
        )
        #expect(presentation.visiblePrompt != nil)
        #expect(presentation.lastAttemptRejected)

        // A match then hides it while the prompt is on its way out.
        presentation.observeResponse(
            response(target: target, sessionID: "session-1", generation: 1, outcome: .match, correlationID: "match-1"),
            epoch: epoch,
            reoffersAfterNonMatch: true
        )
        #expect(presentation.visiblePrompt == nil)
        presentation.observePrompt(waiting, epoch: epoch)
        #expect(presentation.visiblePrompt == nil)

        // Closed, then a new prompt: a fresh request, no rejection carried over.
        presentation.observePrompt(
            prompt(target: target, sessionID: "session-1", generation: 1, active: false),
            epoch: epoch
        )
        presentation.observePrompt(waiting, epoch: epoch)
        #expect(presentation.visiblePrompt == waiting)
        #expect(presentation.lastAttemptRejected == false)
    }

    @Test("A rejection is forgotten when the prompt closes, e.g. cancelled with Back")
    func rejectionClearsWhenPromptCloses() {
        let target = DesktopBiometricsTarget(deviceID: "android:device")
        let epoch = DesktopBiometricsEpoch(target: target, revision: 1)
        let waiting = prompt(target: target, sessionID: "session-1", generation: 1)
        var presentation = BiometricOverlayPresentation()
        presentation.beginEpoch(epoch, existingResponseCorrelationID: nil)
        presentation.observePrompt(waiting, epoch: epoch)
        presentation.observeResponse(
            response(target: target, sessionID: "session-1", generation: 1, outcome: .nonMatch, correlationID: "deny"),
            epoch: epoch,
            reoffersAfterNonMatch: true
        )
        presentation.observePrompt(
            prompt(target: target, sessionID: "session-1", generation: 1, active: false),
            epoch: epoch
        )
        #expect(presentation.visiblePrompt == nil)
        presentation.observePrompt(waiting, epoch: epoch)
        #expect(presentation.lastAttemptRejected == false)
    }

    @Test("Where the device shows its own retry, a non-match hides the notice like a match")
    func nonMatchStepsAsideWhenPromptVisible() {
        let target = DesktopBiometricsTarget(deviceID: "ios:device")
        let epoch = DesktopBiometricsEpoch(target: target, revision: 1)
        let waiting = prompt(target: target, sessionID: "session-1", generation: 1)
        var presentation = BiometricOverlayPresentation()
        presentation.beginEpoch(epoch, existingResponseCorrelationID: nil)
        presentation.observePrompt(waiting, epoch: epoch)
        presentation.observeResponse(
            response(target: target, sessionID: "session-1", generation: 1, outcome: .nonMatch, correlationID: "deny"),
            epoch: epoch,
            reoffersAfterNonMatch: false
        )
        #expect(presentation.visiblePrompt == nil)
        presentation.observePrompt(waiting, epoch: epoch)
        #expect(presentation.visiblePrompt == nil)
        #expect(presentation.lastAttemptRejected == false)
    }

    private func prompt(
        target: DesktopBiometricsTarget,
        sessionID: String,
        generation: UInt64,
        active: Bool = true,
        correlationID: String = "prompt"
    ) -> DesktopBiometricPromptSnapshot {
        DesktopBiometricPromptSnapshot(
            target: target,
            sessionID: sessionID,
            generation: generation,
            active: active,
            modality: .face,
            anchor: DesktopBiometricAnchor(x: 0.35, y: 0.4, width: 0.3, height: 0.1),
            correlationID: correlationID
        )
    }

    private func response(
        target: DesktopBiometricsTarget,
        sessionID: String,
        generation: UInt64,
        outcome: DesktopBiometricMatchOutcome = .match,
        correlationID: String
    ) -> DesktopBiometricMatchReceipt {
        DesktopBiometricMatchReceipt(
            target: target,
            sessionID: sessionID,
            generation: generation,
            outcome: outcome,
            correlationID: correlationID
        )
    }
}
