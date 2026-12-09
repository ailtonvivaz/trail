import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class AccessibilitySettingsController {
    private(set) var presentationState: AccessibilitySettingsPresentationState = .idle
    private(set) var capability: DesktopAccessibilityCapability?
    private(set) var baseline: DesktopAccessibilitySettings?
    private(set) var current: DesktopAccessibilitySettings?
    private(set) var mutatingKey: DesktopAccessibilitySettingKey?
    /// The value `mutatingKey` is being set to.
    private var mutatingValue: String?
    private(set) var isRestoring = false
    var presentedError: PresentationError?

    private let deviceID: String
    private let service: any DesktopAccessibilityServicing
    private var isFollowing = false
    private var mutationTask: Task<Void, Never>?
    private var pendingMutations: [DesktopAccessibilitySettingKey: String] = [:]
    private var lifecycleRevision: UInt64 = 0

    init(deviceID: String, service: any DesktopAccessibilityServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    var hasConfirmedChanges: Bool {
        guard let baseline, let current else { return false }
        return baseline.settings != current.settings
    }

    /// Follows the device's settings until the caller's task ends (the daemon's
    /// `accessibilitySettings` observation): the first reading opens the form, later ones update
    /// it, so a change made in the device's own Settings, by the CLI or by an agent shows while the
    /// tab is open, with no reload. A reading never lands over a change being applied: its receipt
    /// is the truth until it lands.
    func follow() async {
        guard !isFollowing else { return }
        isFollowing = true
        defer { isFollowing = false }
        if current == nil { presentationState = .loading }
        let observation = await service.observeAccessibilitySettings(deviceID: deviceID)
        do {
            for try await observed in observation {
                try Task.checkCancellation()
                switch observed {
                case let .value(reading):
                    // The capability read that failed before is retried with each reading.
                    await loadCapabilityIfNeeded()
                    if let capability, !capability.canReadSettings {
                        presentationState = .unavailable(PresentationError(
                            kind: .capability,
                            localizationKey: "error.capability_unavailable",
                            technicalCode: capability.settingsRead.diagnostic?.code
                                ?? "accessibility_settings_unavailable",
                            retryable: false
                        ))
                        continue
                    }
                    switch reading {
                    case let .success(settings): applyFollowed(settings)
                    case let .failure(error): applyFailedReading(error)
                    }
                case let .stale(error):
                    DesktopLog.tools.debug(
                        "Accessibility settings follow lost the daemon; the client reconnects: \(error: error)"
                    )
                case .current, .gap:
                    break
                }
            }
        } catch is CancellationError {
            DesktopLog.tools.debug("Accessibility settings follow cancelled")
        } catch {
            DesktopLog.tools.debug("Accessibility settings follow ended: \(error: error)")
            if current == nil { presentationState = .failed(PresentationError.map(error)) }
        }
    }

    private func loadCapabilityIfNeeded() async {
        guard capability == nil else { return }
        do {
            capability = try await service.accessibilityCapability(deviceID: deviceID)
        } catch {
            DesktopLog.tools.debug(
                "Accessibility capability read failed; retried with the next reading: \(error: error)"
            )
        }
    }

    private func applyFollowed(_ settings: DesktopAccessibilitySettings) {
        guard mutationTask == nil else { return }
        // An unchanged value is not written again, so the views reading it are not redrawn.
        if current != settings { current = settings }
        if baseline == nil { baseline = settings }
        if presentationState != .ready { presentationState = .ready }
    }

    /// An unavailable reading shows only while there is no form; the next reading replaces it.
    private func applyFailedReading(_ error: any Error) {
        DesktopLog.tools.debug("Accessibility settings reading unavailable: \(error: error)")
        guard current == nil else { return }
        presentationState = .failed(PresentationError.map(error))
    }

    /// The value a setting was moved to and the device has not confirmed yet; nil when none.
    func pendingValue(for key: DesktopAccessibilitySettingKey) -> String? {
        pendingMutations[key] ?? (mutatingKey == key ? mutatingValue : nil)
    }

    func requestMutation(key: DesktopAccessibilitySettingKey, value: String) {
        guard let capability, capability.canSetSettings,
              let current,
              let state = current.state(for: key),
              state.supported,
              let descriptor = current.descriptor(for: key),
              descriptor.acceptedValues.contains(value),
              state.value != value
        else { return }
        pendingMutations[key] = value
        guard mutationTask == nil else { return }
        let revision = lifecycleRevision
        mutationTask = Task { [weak self] in
            await self?.drainMutations(revision: revision)
        }
    }

    func restore() {
        guard mutationTask == nil,
              !isRestoring,
              let capability,
              capability.canRestoreSettings,
              let baseline,
              hasConfirmedChanges
        else { return }
        isRestoring = true
        let revision = lifecycleRevision
        mutationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                mutationTask = nil
                isRestoring = false
            }
            do {
                let restored = try await DeviceEffectConfirmation.run(confirmed: true) {
                    try await service.restoreAccessibilitySettings(
                        deviceID: deviceID,
                        settings: baseline
                    )
                }
                try Task.checkCancellation()
                guard revision == lifecycleRevision else { return }
                current = restored
                presentationState = .ready
            } catch is CancellationError {
                DesktopLog.tools.debug("Accessibility settings restore cancelled")
            } catch {
                guard revision == lifecycleRevision else { return }
                let mapped = PresentationError.map(error)
                // The alert says it; the form stays, since no reading would bring it back.
                presentedError = mapped
            }
        }
    }

    func stop() async {
        lifecycleRevision &+= 1
        let mutation = mutationTask
        mutationTask = nil
        mutation?.cancel()
        await mutation?.value
        pendingMutations.removeAll()
        mutatingKey = nil
        isRestoring = false
        capability = nil
        baseline = nil
        current = nil
        presentedError = nil
        presentationState = .idle
    }

    private func drainMutations(revision: UInt64) async {
        defer {
            mutationTask = nil
            mutatingKey = nil
            mutatingValue = nil
        }
        while !Task.isCancelled, revision == lifecycleRevision,
              let key = DesktopAccessibilitySettingKey.allCases.first(where: {
                  pendingMutations[$0] != nil
              }),
              let value = pendingMutations.removeValue(forKey: key)
        {
            mutatingKey = key
            mutatingValue = value
            do {
                let receipt = try await DeviceEffectConfirmation.run(confirmed: true) {
                    try await service.applyAccessibilitySetting(
                        deviceID: deviceID,
                        key: key,
                        value: value
                    )
                }
                try Task.checkCancellation()
                guard revision == lifecycleRevision else { return }
                current = current?.replacing(receipt.current)
                presentationState = .ready
            } catch is CancellationError {
                DesktopLog.tools.debug("Accessibility setting mutation cancelled")
                return
            } catch {
                guard revision == lifecycleRevision else { return }
                pendingMutations.removeAll()
                let mapped = PresentationError.map(error)
                // The alert says it; the form stays, since no reading would bring it back.
                presentedError = mapped
                return
            }
        }
    }
}
