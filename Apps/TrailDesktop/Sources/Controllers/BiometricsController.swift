import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class BiometricsController {
    private(set) var presentationState: BiometricsPresentationState = .inactive
    private(set) var capability: DesktopBiometricsCapability?
    private(set) var prompt: DesktopBiometricPromptSnapshot?
    private(set) var enrollment: DesktopBiometricEnrollmentSnapshot?
    private(set) var lastResponse: DesktopBiometricMatchReceipt?
    private(set) var mutation: DesktopBiometricsMutation?
    private(set) var epoch: DesktopBiometricsEpoch?
    var presentedError: PresentationError? {
        // Any write makes the error sticky; the monitor marks its own right after writing it.
        didSet { presentedErrorIsMonitoring = false }
    }
    /// The shown error came from the monitor (a failed prompt read), so the next good read clears
    /// it. An enroll/remove/response failure stays until dismissed: every prompt the observation
    /// pushes would otherwise wipe it before anyone could read it.
    private var presentedErrorIsMonitoring = false

    private let target: DesktopBiometricsTarget
    private let service: any DesktopBiometricsServicing
    /// Who needs the monitor now. It runs while anyone does and stops when the last one leaves.
    private var demands: Set<Consumer> = []
    /// What the last reconciliation applied, so a repeated demand does not restart the monitor.
    private var monitoringWanted = false
    /// Bumped whenever Trail itself writes enrollment: a poll that began before the write is stale.
    private var enrollmentWriteRevision: UInt64 = 0
    private var lifecycleRevision: UInt64 = 0
    private var monitoringTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?

    /// Enrolling walks the device's own Settings screens (the Android Emulator): Trail asks first,
    /// and the mirror takes no input while it runs. Instances change enrollment in the engine.
    let enrollmentDrivesDeviceUI: Bool
    /// The user turned enrollment on where it drives the device's Settings; waits for an answer.
    private(set) var enrollmentConfirmationRequested = false
    /// Trail is driving the device's Settings to enroll: any input from the user would derail it.
    var isEnrollingOnDevice: Bool {
        enrollmentDrivesDeviceUI && mutation == .enrollment(true)
    }

    var isMonitoring: Bool { monitoringTask != nil }
    var isMutating: Bool { mutationTask != nil }
    var canSetEnrollment: Bool {
        mutationTask == nil && capability?.setEnrollment.isUsable == true
    }

    func canRespond(_ outcome: DesktopBiometricMatchOutcome) -> Bool {
        mutationTask == nil
            && capability?.responseAvailability(for: outcome).isUsable == true
    }

    init(
        deviceID: String,
        service: any DesktopBiometricsServicing,
        enrollmentDrivesDeviceUI: Bool = false
    ) {
        self.enrollmentDrivesDeviceUI = enrollmentDrivesDeviceUI
        target = DesktopBiometricsTarget(deviceID: deviceID)
        self.service = service
    }

    /// The parts of the app that need the monitor.
    enum Consumer: Hashable, Sendable {
        /// The notice over the mirror: an app is selected, so its prompt must be answerable from
        /// any inspector tab. Detection is device-wide on both platforms.
        case promptNotice
        /// The Permissions tab, which also shows and keeps enrollment current.
        case enrollmentUI
    }

    /// Holds the monitor for `consumer` until the calling task is cancelled (a view's `.task`).
    func hold(_ consumer: Consumer) async {
        await setDemand(consumer, active: true)
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(3_600))
            } catch {
                DesktopLog.tools.debug(
                    "Biometrics demand released for device \(self.target.deviceID, privacy: .id): \(String(describing: consumer), privacy: .private)"
                )
                break
            }
        }
        await setDemand(consumer, active: false)
    }

    func setDemand(_ consumer: Consumer, active: Bool) async {
        if active {
            let inserted = demands.insert(consumer).inserted
            if inserted, consumer == .enrollmentUI, monitoringWanted {
                // A monitor that already ended (unavailable, failed) starts over for the tab, as
                // opening it always did; a running one already follows enrollment.
                guard monitoringTask != nil else {
                    await restartMonitoring()
                    return
                }
            }
        } else {
            demands.remove(consumer)
        }
        let wanted = !demands.isEmpty
        guard wanted != monitoringWanted else { return }
        monitoringWanted = wanted
        if wanted {
            await restartMonitoring()
        } else {
            await stopMonitoring()
        }
    }

    /// The enrollment toggle: turning it on where it drives the device's Settings asks first.
    func requestEnrollment(_ enrolled: Bool) {
        guard enrolled, enrollmentDrivesDeviceUI else {
            setEnrollment(enrolled)
            return
        }
        guard canSetEnrollment else { return }
        enrollmentConfirmationRequested = true
    }

    func confirmEnrollment() {
        guard enrollmentConfirmationRequested else { return }
        enrollmentConfirmationRequested = false
        setEnrollment(true)
    }

    func cancelEnrollmentConfirmation() {
        enrollmentConfirmationRequested = false
    }

    func setEnrollment(_ enrolled: Bool) {
        guard mutationTask == nil else { return }
        guard let operation = capability?.setEnrollment, operation.isUsable else {
            presentedError = Self.capabilityError(
                capability?.setEnrollment,
                fallbackCode: "biometrics_set_enrollment_unavailable"
            )
            return
        }
        beginMutation(.enrollment(enrolled))
    }

    func respond(_ outcome: DesktopBiometricMatchOutcome) {
        guard mutationTask == nil else { return }
        let operation = capability?.responseAvailability(for: outcome)
        guard operation?.isUsable == true else {
            presentedError = Self.capabilityError(
                operation,
                fallbackCode: outcome == .match
                    ? "biometrics_match_unavailable"
                    : "biometrics_non_match_unavailable"
            )
            return
        }
        beginMutation(.response(outcome))
    }

    /// Ends monitoring for good (the workspace closes), whoever still holds it.
    func stop() async {
        demands.removeAll()
        monitoringWanted = false
        await stopMonitoring()
    }

    private func stopMonitoring() async {
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        let monitoringTask = self.monitoringTask
        let mutationTask = self.mutationTask
        self.monitoringTask = nil
        self.mutationTask = nil
        monitoringTask?.cancel()
        mutationTask?.cancel()
        await monitoringTask?.value
        await mutationTask?.value
        // A demand that came back while this waited already started a newer monitor: keep it.
        guard lifecycleRevision == revision else { return }
        resetAll()
    }

    private func restartMonitoring() async {
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        let oldTask = monitoringTask
        let oldMutationTask = mutationTask
        monitoringTask = nil
        mutationTask = nil
        oldTask?.cancel()
        oldMutationTask?.cancel()
        await oldTask?.value
        await oldMutationTask?.value
        guard lifecycleRevision == revision else { return }

        mutation = nil
        capability = nil
        prompt = nil
        enrollment = nil
        lastResponse = nil
        presentedError = nil
        let epoch = DesktopBiometricsEpoch(target: target, revision: revision)
        self.epoch = epoch
        presentationState = .loading

        let service = self.service
        let update: UpdateHandler = { [weak self] update in
            self?.apply(update, epoch: epoch)
        }
        let writeRevision: WriteRevisionProvider = { [weak self] in
            self?.enrollmentWriteRevision ?? 0
        }
        monitoringTask = Task {
            await Self.runMonitoringLoop(
                service: service,
                target: epoch.target,
                update: update,
                writeRevision: writeRevision
            )
            await update(.finished)
        }
    }

    private func beginMutation(_ mutation: DesktopBiometricsMutation) {
        guard mutationTask == nil, let epoch else { return }
        self.mutation = mutation
        presentedError = nil
        let service = self.service
        mutationTask = Task { [weak self] in
            do {
                let result: MutationResult = switch mutation {
                case let .enrollment(enrolled):
                    .enrollment(try await service.setBiometricEnrollment(
                        deviceID: epoch.target.deviceID,
                        enrolled: enrolled
                    ))
                case let .response(outcome):
                    .response(try await service.respondToBiometricPrompt(
                        deviceID: epoch.target.deviceID,
                        outcome: outcome
                    ))
                }
                try Task.checkCancellation()
                guard let self, self.epoch == epoch else { return }
                switch result {
                case let .enrollment(snapshot):
                    enrollment = snapshot
                    enrollmentWriteRevision &+= 1
                case let .response(receipt):
                    lastResponse = receipt
                }
                finishMutation(epoch: epoch)
            } catch is CancellationError {
                DesktopLog.tools.debug(
                    "Biometrics mutation cancelled for device \(epoch.target.deviceID, privacy: .id)"
                )
            } catch {
                guard let self, self.epoch == epoch else { return }
                presentedError = Self.presentationError(error)
                finishMutation(epoch: epoch)
                DesktopLog.tools.error(
                    "Biometrics mutation failed for device \(epoch.target.deviceID, privacy: .id)"
                )
            }
        }
    }

    private func finishMutation(epoch: DesktopBiometricsEpoch) {
        guard self.epoch == epoch else { return }
        mutation = nil
        mutationTask = nil
    }

    private func resetAll() {
        enrollmentConfirmationRequested = false
        capability = nil
        prompt = nil
        enrollment = nil
        lastResponse = nil
        mutation = nil
        epoch = nil
        presentedError = nil
        presentationState = .inactive
    }

    private func apply(_ update: PipelineUpdate, epoch: DesktopBiometricsEpoch) {
        guard self.epoch == epoch else { return }
        switch update {
        case let .capability(capability):
            self.capability = capability
        case let .enrollment(snapshot):
            enrollment = snapshot
        case let .polledEnrollment(snapshot, writeRevision):
            // Trail's own enroll/remove is in flight or landed after this read began: it wins.
            guard mutationTask == nil, writeRevision == enrollmentWriteRevision else { return }
            if enrollment?.enrolled != snapshot.enrolled || enrollment?.sensor != snapshot.sensor {
                enrollment = snapshot
            }
        case let .prompt(snapshot):
            // Pushed on every change of the whole reading (Session and generation included): writing
            // an unchanged prompt still invalidates every view that reads it, which closes an open
            // menu in the device toolbar.
            if prompt.map({ !$0.observesSame(as: snapshot) }) ?? true { prompt = snapshot }
            if presentationState != .ready { presentationState = .ready }
            if presentedErrorIsMonitoring { presentedError = nil }
        case .ready:
            presentationState = .ready
        case let .recoverableFailure(error):
            presentationState = .ready
            presentedError = error
            presentedErrorIsMonitoring = true
        case let .unavailable(error):
            presentationState = .unavailable(error)
        case let .failed(error):
            presentationState = .failed(error)
        case .finished:
            monitoringTask = nil
        }
    }
}

private extension BiometricsController {
    enum PipelineUpdate: Sendable {
        case capability(DesktopBiometricsCapability)
        case enrollment(DesktopBiometricEnrollmentSnapshot)
        /// A reading the daemon pushed, tagged with the write revision current when it arrived.
        case polledEnrollment(DesktopBiometricEnrollmentSnapshot, writeRevision: UInt64)
        case prompt(DesktopBiometricPromptSnapshot)
        case ready
        case recoverableFailure(PresentationError)
        case unavailable(PresentationError)
        case failed(PresentationError)
        case finished
    }

    enum MutationResult: Sendable {
        case enrollment(DesktopBiometricEnrollmentSnapshot)
        case response(DesktopBiometricMatchReceipt)
    }

    typealias UpdateHandler = @MainActor @Sendable (PipelineUpdate) -> Void
    typealias WriteRevisionProvider = @MainActor @Sendable () -> UInt64



    nonisolated static func runMonitoringLoop(
        service: any DesktopBiometricsServicing,
        target: DesktopBiometricsTarget,
        update: @escaping UpdateHandler,
        writeRevision: @escaping WriteRevisionProvider
    ) async {
        do {
            let capability = try await service.biometricsCapability(deviceID: target.deviceID)
            try Task.checkCancellation()
            await update(.capability(capability))
            guard capability.hasUsableOperation else {
                await update(.unavailable(capabilityError(
                    capability.detectPrompt,
                    fallbackCode: "biometrics_capability_unavailable"
                )))
                return
            }

            if capability.getEnrollment.isUsable {
                do {
                    let enrollment = try await service.biometricEnrollment(deviceID: target.deviceID)
                    try Task.checkCancellation()
                    await update(.enrollment(enrollment))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    await update(.recoverableFailure(presentationError(error)))
                }
            }

            guard capability.detectPrompt.isUsable else {
                await update(.ready)
                return
            }

            await update(.ready)
            // The daemon's `biometricEnrollment` observation, beside the prompt's: it reads only
            // when the enrollment may have changed (Trail's own write, the platform's signal).
            let enrollmentFollow: Task<Void, Never>? = capability.getEnrollment.isUsable
                ? Task {
                    await followEnrollment(
                        service: service,
                        target: target,
                        update: update,
                        writeRevision: writeRevision
                    )
                }
                : nil
            defer { enrollmentFollow?.cancel() }
            await followPrompt(service: service, target: target, update: update)
        } catch is CancellationError {
            DesktopLog.tools.debug(
                "Biometrics capability discovery cancelled for device \(target.deviceID, privacy: .id)"
            )
        } catch {
            await update(.failed(presentationError(error)))
        }
    }

    /// Follows the daemon's `biometricPrompt` observation (read every 350 ms there, pushed on
    /// change) until the monitor is cancelled, a reading fails for good or the daemon ends it.
    nonisolated static func followPrompt(
        service: any DesktopBiometricsServicing,
        target: DesktopBiometricsTarget,
        update: @escaping UpdateHandler
    ) async {
        var lastPrompt: DesktopBiometricPromptSnapshot?
        do {
            for try await observed in await service.observeBiometricPrompt(deviceID: target.deviceID) {
                try Task.checkCancellation()
                switch observed {
                case let .value(.success(prompt)):
                    lastPrompt = prompt
                    await update(.prompt(prompt))
                case let .value(.failure(error)):
                    let mapped = presentationError(error)
                    await update(.recoverableFailure(mapped))
                    // A replaced Session (reconnect, restart, another client taking the device)
                    // answers session_stale once; the device is still there, so the monitor goes
                    // on. Ending here left the sensor pill and the prompt card gone for good.
                    guard mapped.retryable || mapped.technicalCode == "session_stale" else {
                        DesktopLog.tools.debug(
                            "Biometrics prompt monitoring ended for device \(target.deviceID, privacy: .hash): \(error: mapped)"
                        )
                        return
                    }
                case let .stale(error):
                    // The daemon is out of reach while the client reconnects: the prompt may be old.
                    await update(.recoverableFailure(error))
                case .current:
                    // Reconnected and nothing changed: the prompt shown is still the device's.
                    if let lastPrompt { await update(.prompt(lastPrompt)) }
                case .gap:
                    DesktopLog.tools.debug(
                        "Biometrics prompt observation reported a gap for device \(target.deviceID, privacy: .hash)"
                    )
                }
            }
            DesktopLog.tools.debug(
                "Biometrics prompt observation ended for device \(target.deviceID, privacy: .hash)"
            )
        } catch is CancellationError {
            DesktopLog.tools.debug(
                "Biometrics prompt monitoring cancelled for device \(target.deviceID, privacy: .hash)"
            )
        } catch {
            let mapped = presentationError(error)
            DesktopLog.tools.debug(
                "Biometrics prompt observation failed for device \(target.deviceID, privacy: .hash): \(error: mapped)"
            )
            await update(.recoverableFailure(mapped))
        }
    }

    /// Follows the daemon's `biometricEnrollment` observation, so a face or fingerprint enrolled
    /// outside Trail (the device's Settings, `adb`, `simctl`) shows. A failed reading keeps what
    /// the tab shows: the read at activation already surfaced errors.
    nonisolated static func followEnrollment(
        service: any DesktopBiometricsServicing,
        target: DesktopBiometricsTarget,
        update: @escaping UpdateHandler,
        writeRevision: @escaping WriteRevisionProvider
    ) async {
        do {
            for try await observed in await service.observeBiometricEnrollment(deviceID: target.deviceID) {
                try Task.checkCancellation()
                switch observed {
                case let .value(.success(enrollment)):
                    let revision = await writeRevision()
                    await update(.polledEnrollment(enrollment, writeRevision: revision))
                case let .value(.failure(error)):
                    DesktopLog.tools.debug(
                        "Biometrics enrollment reading failed for device \(target.deviceID, privacy: .hash): \(error: error)"
                    )
                case .stale, .current, .gap:
                    break
                }
            }
        } catch is CancellationError {
            DesktopLog.tools.debug(
                "Biometrics enrollment follow stopped for device \(target.deviceID, privacy: .hash)"
            )
        } catch {
            DesktopLog.tools.debug(
                "Biometrics enrollment follow ended for device \(target.deviceID, privacy: .id): \(error: error)"
            )
        }
    }

    nonisolated static func capabilityError(
        _ availability: DesktopBiometricsOperationAvailability?,
        fallbackCode: String
    ) -> PresentationError {
        PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: availability?.diagnostic?.code ?? fallbackCode,
            retryable: false
        )
    }

    nonisolated static func presentationError(_ error: any Error) -> PresentationError {
        if let serviceError = error as? DesktopBiometricsServiceError {
            return PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: serviceError.technicalCode,
                retryable: false
            )
        }
        return PresentationError.map(error)
    }
}
