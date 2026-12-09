import Foundation

struct BiometricOverlayPresentation: Hashable, Sendable {
    private(set) var epoch: DesktopBiometricsEpoch?
    private(set) var visiblePrompt: DesktopBiometricPromptSnapshot?
    private var suppressedPrompt: PromptLifecycle?
    /// The prompt that took a non-match and still waits for a finger ("not recognized, try again").
    private var rejectedPrompt: PromptLifecycle?
    private var processedResponseCorrelationID: String?

    /// The visible prompt already rejected an answer from Trail and waits for another.
    var lastAttemptRejected: Bool {
        guard let epoch, let visiblePrompt, let rejectedPrompt else { return false }
        return rejectedPrompt == PromptLifecycle(epoch: epoch, prompt: visiblePrompt)
    }

    mutating func beginEpoch(
        _ nextEpoch: DesktopBiometricsEpoch?,
        existingResponseCorrelationID: String?
    ) {
        guard nextEpoch != epoch else { return }
        epoch = nextEpoch
        visiblePrompt = nil
        suppressedPrompt = nil
        rejectedPrompt = nil
        // A receipt retained by a previous controller epoch is historical. Marking it observed
        // prevents it from suppressing the first prompt produced by the new monitoring loop.
        processedResponseCorrelationID = existingResponseCorrelationID
    }

    mutating func observePrompt(
        _ prompt: DesktopBiometricPromptSnapshot?,
        epoch observedEpoch: DesktopBiometricsEpoch?
    ) {
        // Updates belonging to an earlier monitoring task are ignored instead of clearing a
        // newer prompt that is already visible.
        guard let observedEpoch, observedEpoch == epoch else { return }
        guard let prompt else {
            visiblePrompt = nil
            return
        }
        guard prompt.target == observedEpoch.target else { return }
        guard prompt.active else {
            visiblePrompt = nil
            suppressedPrompt = nil
            rejectedPrompt = nil
            return
        }
        let lifecycle = PromptLifecycle(epoch: observedEpoch, prompt: prompt)
        visiblePrompt = suppressedPrompt == lifecycle ? nil : prompt
    }

    /// A match hides the notice until the prompt closes: the polls that still see it on its way out
    /// must not bring the notice back. A non-match leaves a prompt open that asks again; where the
    /// prompt cannot be seen in the mirror (`reoffersAfterNonMatch`, Android's BiometricPrompt is a
    /// secure window that mirrors black), the notice stays so the user can answer again or cancel.
    /// Elsewhere (the iOS sheet) the device shows its own retry, so the notice steps aside.
    mutating func observeResponse(
        _ response: DesktopBiometricMatchReceipt?,
        epoch observedEpoch: DesktopBiometricsEpoch?,
        reoffersAfterNonMatch: Bool
    ) {
        guard let observedEpoch,
              observedEpoch == epoch,
              let response,
              response.correlationID != processedResponseCorrelationID
        else { return }
        processedResponseCorrelationID = response.correlationID

        guard let visiblePrompt,
              response.target == observedEpoch.target,
              response.target == visiblePrompt.target,
              response.sessionID == visiblePrompt.sessionID,
              response.generation == visiblePrompt.generation
        else { return }
        let lifecycle = PromptLifecycle(epoch: observedEpoch, prompt: visiblePrompt)
        if response.outcome == .nonMatch, reoffersAfterNonMatch {
            rejectedPrompt = lifecycle
            return
        }
        rejectedPrompt = nil
        suppressedPrompt = lifecycle
        self.visiblePrompt = nil
    }

    mutating func cancel() {
        epoch = nil
        visiblePrompt = nil
        suppressedPrompt = nil
        rejectedPrompt = nil
        processedResponseCorrelationID = nil
    }
}

private extension BiometricOverlayPresentation {
    struct PromptLifecycle: Hashable, Sendable {
        let epoch: DesktopBiometricsEpoch
        let target: DesktopBiometricsTarget
        let sessionID: String
        let generation: UInt64
        let modality: DesktopBiometricModality
        let anchor: DesktopBiometricAnchor?

        init(epoch: DesktopBiometricsEpoch, prompt: DesktopBiometricPromptSnapshot) {
            self.epoch = epoch
            target = prompt.target
            sessionID = prompt.sessionID
            generation = prompt.generation
            modality = prompt.modality
            anchor = prompt.anchor
        }
    }
}
