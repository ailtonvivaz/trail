import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class PerformanceController {
    private(set) var capability: DesktopPerformanceCapability?
    private(set) var presentationState: PerformancePresentationState = .idle
    private(set) var history: DesktopPerformanceHistory
    private(set) var latestSample: DesktopPerformanceSample?
    private(set) var applicationID: String?
    private(set) var inspectionDate: Date?

    private let deviceID: String
    private let service: any DesktopPerformanceServicing
    private var lifecycleRevision: UInt64 = 0
    private var samplingTask: Task<Void, Never>?
    private var inspectionSnapshot: [DesktopPerformancePoint]?

    var presentedPoints: [DesktopPerformancePoint] {
        inspectionSnapshot ?? history.points
    }

    var selectedPoint: DesktopPerformancePoint? {
        guard let inspectionDate else { return presentedPoints.last }
        return presentedPoints.min { lhs, rhs in
            abs(lhs.capturedAt.timeIntervalSince(inspectionDate))
                < abs(rhs.capturedAt.timeIntervalSince(inspectionDate))
        }
    }

    var isPaused: Bool {
        presentationState == .paused
    }

    var canPause: Bool {
        switch presentationState {
        case .loading, .live, .retrying, .noData, .paused:
            true
        case .idle, .requiresApplication, .unavailable, .failed:
            false
        }
    }

    /// The daemon samples on its own cadence (the `performance` observation topic, one poll per
    /// device and app whoever watches); this controller only follows it.
    init(
        deviceID: String,
        service: any DesktopPerformanceServicing,
        historyCapacity: Int = 180
    ) {
        precondition(historyCapacity > 0)
        self.deviceID = deviceID
        self.service = service
        self.history = DesktopPerformanceHistory(capacity: historyCapacity)
    }

    func activate(applicationID: String?) async {
        let normalized = applicationID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextApplicationID = normalized?.isEmpty == false ? normalized : nil
        guard self.applicationID != nextApplicationID || presentationState == .idle else { return }
        await transition(to: nextApplicationID, preserveHistory: false)
    }

    func deactivate() async {
        await transition(to: nil, preserveHistory: false)
    }

    func stop() async {
        applicationID = nil
        lifecycleRevision &+= 1
        await cancelSampling()
        resetAll(to: .idle)
    }

    func togglePause() async {
        guard canPause else { return }
        if isPaused {
            await transition(to: applicationID, preserveHistory: true, force: true)
        } else {
            lifecycleRevision &+= 1
            await cancelSampling()
            presentationState = .paused
        }
    }

    func clear() {
        history.clear()
        latestSample = nil
        endInspection()
    }

    func inspect(at date: Date?) {
        guard let date else {
            endInspection()
            return
        }
        if inspectionSnapshot == nil {
            inspectionSnapshot = history.points
        }
        inspectionDate = date
    }

    func endInspection() {
        inspectionDate = nil
        inspectionSnapshot = nil
    }

    private func transition(
        to nextApplicationID: String?,
        preserveHistory: Bool,
        force: Bool = false
    ) async {
        if !force, applicationID == nextApplicationID, presentationState != .idle { return }

        let targetChanged = applicationID != nextApplicationID
        applicationID = nextApplicationID
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        await cancelSampling()
        guard revision == lifecycleRevision, applicationID == nextApplicationID else { return }

        guard let nextApplicationID else {
            resetAll(to: .requiresApplication)
            return
        }

        if targetChanged || !preserveHistory {
            capability = nil
            history.reset()
            latestSample = nil
            endInspection()
        }
        presentationState = .loading

        let service = self.service
        let deviceID = self.deviceID
        let update: UpdateHandler = { [weak self] update in
            self?.apply(update, revision: revision)
        }
        samplingTask = Task {
            await Self.runSampling(
                service: service,
                deviceID: deviceID,
                applicationID: nextApplicationID,
                update: update
            )
            update(.finished)
        }
    }

    private func cancelSampling() async {
        let task = samplingTask
        samplingTask = nil
        task?.cancel()
        await task?.value
    }

    private func resetAll(to state: PerformancePresentationState) {
        capability = nil
        history.reset()
        latestSample = nil
        endInspection()
        presentationState = state
    }

    private func apply(_ update: PipelineUpdate, revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        switch update {
        case let .capability(capability):
            self.capability = capability
        case let .sample(sample):
            latestSample = sample
            let appendResult = history.append(sample)
            if appendResult == .resetAndInserted {
                endInspection()
            }
            presentationState = Self.sampledState(sample)
        case .current:
            // Reconnected and nothing changed: the last sample stands.
            if let latestSample { presentationState = Self.sampledState(latestSample) }
        case let .retrying(attempt, error):
            presentationState = .retrying(attempt: attempt, error: error)
        case let .unavailable(error):
            presentationState = .unavailable(error)
        case let .failed(error):
            presentationState = .failed(error)
        case .finished:
            samplingTask = nil
        }
    }
}

private extension PerformanceController {
    enum PipelineUpdate: Sendable {
        case capability(DesktopPerformanceCapability)
        case sample(DesktopPerformanceSample)
        /// After a reconnect: the daemon's last sample is still the current one.
        case current
        case retrying(attempt: Int, error: PresentationError)
        case unavailable(PresentationError)
        case failed(PresentationError)
        case finished
    }

    typealias UpdateHandler = @MainActor @Sendable (PipelineUpdate) -> Void

    static func sampledState(_ sample: DesktopPerformanceSample) -> PerformancePresentationState {
        sample.selectedProcessID == nil || !sample.hasObservation ? .noData : .live
    }

    /// Reads the capability once, then follows the daemon's `performance` observation until the
    /// task is cancelled. A failed reading or a lost connection shows as `retrying` and the next
    /// sample on the same stream recovers it: the client reconnects by itself, so nothing here
    /// retries, reopens or backs off.
    nonisolated static func runSampling(
        service: any DesktopPerformanceServicing,
        deviceID: String,
        applicationID: String,
        update: UpdateHandler
    ) async {
        // The capability read is the one thing the topic cannot replace: when it fails, read it
        // again when the topic next speaks or the daemon is back (no retry button).
        while await sample(service: service, deviceID: deviceID, applicationID: applicationID, update: update) {
            let signal = await service.observePerformance(deviceID: deviceID, applicationID: applicationID)
            guard await ObservationRetrySignal.shouldRetry(after: signal) else { return }
        }
    }

    /// True when the capability read failed and may be read again.
    private nonisolated static func sample(
        service: any DesktopPerformanceServicing,
        deviceID: String,
        applicationID: String,
        update: UpdateHandler
    ) async -> Bool {
        do {
            let capability = try await service.performanceCapability(deviceID: deviceID)
            try Task.checkCancellation()
            await update(.capability(capability))
            guard capability.canSample else {
                await update(.unavailable(capabilityUnavailableError(capability)))
                return false
            }

            var retryAttempt = 0
            let observation = await service.observePerformance(
                deviceID: deviceID,
                applicationID: applicationID
            )
            for try await observed in observation {
                switch observed {
                case let .value(.success(sample)):
                    retryAttempt = 0
                    await update(.sample(sample))
                case let .value(.failure(error)):
                    let mapped = presentationError(error)
                    guard mapped.retryable else {
                        await update(.failed(mapped))
                        continue
                    }
                    retryAttempt += 1
                    await update(.retrying(attempt: retryAttempt, error: mapped))
                case let .stale(error):
                    retryAttempt += 1
                    await update(.retrying(attempt: retryAttempt, error: error))
                case .current:
                    retryAttempt = 0
                    await update(.current)
                case .gap:
                    DesktopLog.tools.debug("Performance observation reported a gap; a state topic has none to reload")
                }
            }
            if Task.isCancelled {
                DesktopLog.tools.debug(
                    "Performance sampling cancelled for device \(deviceID, privacy: .hash), application \(applicationID, privacy: .hash)"
                )
            } else {
                DesktopLog.tools.debug(
                    "Performance observation ended by the daemon for device \(deviceID, privacy: .hash), application \(applicationID, privacy: .hash)"
                )
            }
        } catch is CancellationError {
            DesktopLog.tools.debug(
                "Performance sampling cancelled for device \(deviceID, privacy: .hash), application \(applicationID, privacy: .hash)"
            )
        } catch {
            DesktopLog.tools.debug("Performance capability read failed code=\(error: error)")
            await update(.failed(presentationError(error)))
            return true
        }
        return false
    }

    nonisolated static func capabilityUnavailableError(
        _ capability: DesktopPerformanceCapability
    ) -> PresentationError {
        PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: capability.sample.diagnostic?.code ?? "performance_capability_unavailable",
            retryable: false
        )
    }

    nonisolated static func presentationError(_ error: any Error) -> PresentationError {
        if let serviceError = error as? DesktopPerformanceServiceError {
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
