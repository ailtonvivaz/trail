import Foundation
import Observation
import TrailLogging

@MainActor
@Observable
final class DesktopRuntimeOperabilityController {
    private(set) var phase: DesktopRuntimeOperabilityPhase = .idle
    private(set) var snapshot: DesktopRuntimeOperabilitySnapshot?
    private(set) var hasPassedInitialGate = false

    private let service: any DesktopRuntimeOperabilityServicing
    private var catalog: DesktopDeviceCatalog = .empty
    private var discoveryFailureDiagnostic: DesktopRuntimeDiagnostic?
    private var activityFailureDiagnostic: DesktopRuntimeDiagnostic?
    private var latestActivities: [DesktopRuntimeActivity] = []
    private var reprobeTask: Task<Void, Never>?
    private var activityObservationTask: Task<Void, Never>?
    private var hostReadinessObservationTask: Task<Void, Never>?
    private var hostReadinessObservationRevision: UInt64 = 0
    /// The last readiness the daemon pushed; the snapshot is rebuilt from it on every reprobe.
    private var latestHostReadiness: DesktopHostReadiness?
    private var hostReadinessWaiters: [UUID: CheckedContinuation<DesktopHostReadiness, any Error>] = [:]
    private var revision: UInt64 = 0
    private var activityObservationRevision: UInt64 = 0
    /// Losing the daemon is not a degraded runtime: the owner reconnects (bootstrap) and only a
    /// failed reconnect is reported. Called each time the activity observation goes stale (the
    /// daemon connection dropped), so the owner must ignore calls while it is already reconnecting.
    var onDaemonConnectionLost: (@MainActor () -> Void)?

    init(service: any DesktopRuntimeOperabilityServicing) {
        self.service = service
    }

    var requiresInitialGate: Bool { !hasPassedInitialGate }

    /// A newer Trail owns the daemon (F0-11): the app has no daemon to talk to, at launch or after
    /// a reconnect, so the window shows the full newer-Trail state instead of a banner over it.
    var isBlockedByNewerTrail: Bool {
        if case let .failed(error) = phase { return error.newerTrail != nil }
        return false
    }

    /// The readiness gate replaces the window's content: before the first ready runtime, and
    /// whenever a newer Trail blocks this one.
    var requiresGate: Bool { requiresInitialGate || isBlockedByNewerTrail }

    var showsDegradationBanner: Bool {
        guard hasPassedInitialGate, !isBlockedByNewerTrail else { return false }
        switch phase {
        case .failed, .retrying: return true
        case .idle, .probing, .ready: break
        }
        return snapshot?.isDegraded == true
    }

    /// Zero platform toolchains installed: setup guidance instead of a degraded state.
    var requiresConfiguration: Bool {
        if case .ready = phase { return snapshot?.requiresConfiguration == true }
        return false
    }

    var notConfiguredPlatforms: [DesktopPlatformSetup] {
        snapshot?.hostReadiness.notConfiguredPlatforms ?? []
    }

    var statusTitle: LocalizedStringResource {
        switch phase {
        case .probing:
            "runtime.status.checking"
        case .failed:
            "runtime.status.unavailable"
        case .retrying:
            "runtime.status.reconnecting"
        case .ready where requiresConfiguration:
            "runtime.status.configuration_required"
        case .ready where snapshot?.isDegraded == false:
            "runtime.status.ready"
        case .ready:
            "runtime.status.degraded"
        case .idle:
            "runtime.status.unavailable"
        }
    }

    var statusSystemImage: String {
        switch phase {
        case .probing: "waveform.path.ecg"
        case .retrying: "arrow.clockwise.circle"
        case .ready where requiresConfiguration: "wrench.and.screwdriver"
        case .ready where snapshot?.isDegraded == false: "checkmark.circle"
        case .ready: "exclamationmark.triangle"
        case .idle, .failed: "xmark.circle"
        }
    }

    var activityCount: Int { snapshot?.activities.count ?? 0 }
    var isObservingRuntimeActivities: Bool { activityObservationTask != nil }
    var isObservingHostReadiness: Bool { hostReadinessObservationTask != nil }

    func beginBootstrap() {
        reprobeTask?.cancel()
        revision &+= 1
        phase = .probing
    }

    func updateDeviceCatalog(_ catalog: DesktopDeviceCatalog) {
        self.catalog = catalog
        discoveryFailureDiagnostic = nil
        snapshot = snapshot?
            .replacingDeviceCatalog(catalog)
            .replacingSupplementalDiagnostics(
                snapshot?.supplementalDiagnostics.filter {
                    $0.source != .deviceDiscovery
                } ?? []
            )
    }

    func recordDiscoveryFailure(_ error: PresentationError) {
        let diagnostic = Self.diagnostic(source: .deviceDiscovery, error: error)
        discoveryFailureDiagnostic = diagnostic
        if let snapshot {
            let retained = snapshot.supplementalDiagnostics.filter {
                $0.source != .deviceDiscovery
            }
            self.snapshot = snapshot.replacingSupplementalDiagnostics(retained + [diagnostic])
        }
    }

    func recordFailure(_ error: PresentationError) {
        reprobeTask?.cancel()
        revision &+= 1
        phase = .failed(error)
    }

    func recordRetry(_ retry: DesktopBootstrapRetry) {
        reprobeTask?.cancel()
        revision &+= 1
        phase = .retrying(retry)
    }

    func reprobe(selectedDeviceID: String?) {
        startActivityObservationIfNeeded()
        startHostReadinessObservationIfNeeded()
        reprobeTask?.cancel()
        revision &+= 1
        let requestedRevision = revision
        phase = .probing
        reprobeTask = Task { [weak self] in
            await self?.refresh(selectedDeviceID: selectedDeviceID, revision: requestedRevision)
        }
    }

    @discardableResult
    func stop() -> Task<Void, Never>? {
        let pendingReprobe = reprobeTask
        let pendingActivityObservation = activityObservationTask
        let pendingReadinessObservation = hostReadinessObservationTask
        reprobeTask = nil
        activityObservationTask = nil
        hostReadinessObservationTask = nil
        revision &+= 1
        activityObservationRevision &+= 1
        hostReadinessObservationRevision &+= 1
        latestHostReadiness = nil
        failHostReadinessWaiters(CancellationError())
        latestActivities = []
        activityFailureDiagnostic = nil
        snapshot = snapshot?
            .replacingActivities([])
            .replacingSupplementalDiagnostics(
                snapshot?.supplementalDiagnostics.filter { $0.source != .sessions } ?? []
            )
        pendingReprobe?.cancel()
        pendingActivityObservation?.cancel()
        pendingReadinessObservation?.cancel()
        guard pendingReprobe != nil || pendingActivityObservation != nil
                || pendingReadinessObservation != nil else { return nil }
        return Task {
            await pendingReprobe?.value
            await pendingActivityObservation?.value
            await pendingReadinessObservation?.value
        }
    }

    private func allowsSession(deviceID: String) -> Bool {
        catalog.devices.first { $0.id == deviceID }?.allowsWorkspaceSession ?? true
    }

    private func refresh(selectedDeviceID: String?, revision requestedRevision: UInt64) async {
        do {
            let hostReadiness = try await firstHostReadiness()
            let daemonStatus = await service.daemonStatus()
            var supplementalDiagnostics = [
                discoveryFailureDiagnostic,
                activityFailureDiagnostic,
            ].compactMap { $0 }

            let daemonHealth: DesktopDaemonHealth?
            do {
                daemonHealth = try await service.daemonHealth()
                if daemonHealth == nil {
                    supplementalDiagnostics.append(DesktopRuntimeDiagnostic(
                        source: .daemon,
                        code: "daemon_health_unavailable",
                        status: .unavailable,
                        subjectID: nil
                    ))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let mapped = PresentationError.map(error)
                DesktopLog.runtime.debug(
                    "Daemon health projection failed code=\(error: error)"
                )
                daemonHealth = nil
                supplementalDiagnostics.append(Self.diagnostic(
                    source: .daemon,
                    error: mapped
                ))
            }

            // The initial gate is about the host only. Tool capabilities are a per-device Session
            // projection that may wait for a Runner; never hold the live screen behind them.
            if hostReadiness.canUseTrail, requestedRevision == revision {
                hasPassedInitialGate = true
            }

            let toolCapabilities: [DesktopRuntimeToolCapability]
            // Reading them goes through the device's Session: a physical device has none to read
            // until the person uses it, and then the catalog change probes again.
            if let selectedDeviceID, allowsSession(deviceID: selectedDeviceID) {
                do {
                    toolCapabilities = try await service.runtimeToolCapabilities(
                        deviceID: selectedDeviceID
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let mapped = PresentationError.map(error)
                    DesktopLog.runtime.debug(
                        "Runtime Tool projection failed device=\(selectedDeviceID, privacy: .id) code=\(error: error)"
                    )
                    toolCapabilities = []
                    supplementalDiagnostics.append(Self.diagnostic(
                        source: .toolCapabilities,
                        error: mapped,
                        subjectID: selectedDeviceID
                    ))
                }
            } else {
                toolCapabilities = []
            }

            if let discoveryFailureDiagnostic,
               !supplementalDiagnostics.contains(discoveryFailureDiagnostic) {
                supplementalDiagnostics.append(discoveryFailureDiagnostic)
            }

            try Task.checkCancellation()
            guard requestedRevision == revision else {
                DesktopLog.runtime.debug(
                    "Discarding stale runtime operability projection revision=\(requestedRevision, privacy: .public)"
                )
                return
            }

            snapshot = DesktopRuntimeOperabilitySnapshot(
                daemonStatus: daemonStatus,
                daemonHealth: daemonHealth,
                hostReadiness: hostReadiness,
                deviceCatalog: catalog,
                activities: latestActivities,
                toolCapabilities: toolCapabilities,
                supplementalDiagnostics: supplementalDiagnostics
            )
            phase = .ready
            if hostReadiness.canUseTrail {
                hasPassedInitialGate = true
            }
        } catch is CancellationError {
            DesktopLog.runtime.debug("Runtime operability reprobe cancelled")
        } catch {
            guard requestedRevision == revision else { return }
            let mapped = PresentationError.map(error)
            phase = .failed(mapped)
            DesktopLog.runtime.error(
                "Runtime operability reprobe failed code=\(error: error)"
            )
        }
    }

    /// The pushed readiness: the last value, or the first one the daemon sends. Never a request.
    private func firstHostReadiness() async throws -> DesktopHostReadiness {
        if let latestHostReadiness { return latestHostReadiness }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let latestHostReadiness {
                    continuation.resume(returning: latestHostReadiness)
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    hostReadinessWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.hostReadinessWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func failHostReadinessWaiters(_ error: any Error) {
        let waiters = hostReadinessWaiters
        hostReadinessWaiters = [:]
        for waiter in waiters.values { waiter.resume(throwing: error) }
    }

    /// One readiness observation, alive until `stop()` or until the daemon ends it for good. The
    /// client reconnects and resubscribes by itself; a value pushed later replaces the snapshot's
    /// readiness without any reprobe.
    private func startHostReadinessObservationIfNeeded() {
        guard hostReadinessObservationTask == nil else { return }
        hostReadinessObservationRevision &+= 1
        let requestedRevision = hostReadinessObservationRevision
        let service = service
        hostReadinessObservationTask = Task { [weak self] in
            let observations = await service.observeHostReadiness()
            do {
                for try await observed in observations {
                    guard let self, !Task.isCancelled else { break }
                    self.applyHostReadinessObservation(observed, revision: requestedRevision)
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Host readiness observation cancelled")
            } catch {
                DesktopLog.runtime.debug(
                    "Host readiness observation ended code=\(error: error)"
                )
                self?.hostReadinessObservationDidFail(error, revision: requestedRevision)
            }
            self?.hostReadinessObservationDidFinish(revision: requestedRevision)
        }
    }

    private func hostReadinessObservationDidFail(_ error: any Error, revision requestedRevision: UInt64) {
        guard requestedRevision == hostReadinessObservationRevision else { return }
        failHostReadinessWaiters(error)
    }

    private func hostReadinessObservationDidFinish(revision requestedRevision: UInt64) {
        guard requestedRevision == hostReadinessObservationRevision else { return }
        hostReadinessObservationTask = nil
        // Ended with nobody having heard a value: do not leave a gate waiting.
        failHostReadinessWaiters(CancellationError())
    }

    private func applyHostReadinessObservation(
        _ observed: DesktopObserved<DesktopHostReadiness>,
        revision requestedRevision: UInt64
    ) {
        guard requestedRevision == hostReadinessObservationRevision else { return }
        switch observed {
        case let .value(hostReadiness):
            latestHostReadiness = hostReadiness
            let waiters = hostReadinessWaiters
            hostReadinessWaiters = [:]
            for waiter in waiters.values { waiter.resume(returning: hostReadiness) }
            snapshot = snapshot?.replacingHostReadiness(hostReadiness)
            if hostReadiness.canUseTrail { hasPassedInitialGate = true }
        case .current:
            break
        case let .stale(error):
            // The daemon connection is the activity observation's concern (it reconnects the
            // Desktop); the last readiness stands until the resubscribe pushes the next value.
            DesktopLog.runtime.debug("Host readiness observation stale code=\(error: error)")
        case .gap:
            DesktopLog.runtime.debug("Host readiness observation reported a gap; the next value replaces it")
        }
    }

    /// One activity observation, alive until `stop()` or until the daemon ends it for good. The
    /// client below reconnects and resubscribes by itself (also to a restarted daemon), so a
    /// dropped connection only shows as `.stale` and is never reopened here; a reprobe after the
    /// stream ended opens the next one.
    private func startActivityObservationIfNeeded() {
        guard activityObservationTask == nil else { return }
        activityObservationRevision &+= 1
        let requestedRevision = activityObservationRevision
        let service = service
        activityObservationTask = Task { [weak self] in
            let observations = await service.observeRuntimeActivities()
            do {
                for try await observed in observations {
                    guard let self, !Task.isCancelled else { break }
                    self.applyActivityObservation(observed, revision: requestedRevision)
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Runtime activity observation cancelled")
            } catch {
                let mapped = PresentationError.map(error)
                DesktopLog.runtime.debug(
                    "Runtime activity observation ended code=\(error: mapped)"
                )
                // Ended for good (the daemon ended the subscription, or the connection cannot be
                // used at all): a diagnostic until a reprobe opens the next observation.
                self?.recordActivityFailure(
                    Self.diagnostic(source: .sessions, error: mapped),
                    revision: requestedRevision
                )
            }
            self?.activityObservationDidFinish(revision: requestedRevision)
        }
    }

    private func activityObservationDidFinish(revision requestedRevision: UInt64) {
        guard requestedRevision == activityObservationRevision else { return }
        activityObservationTask = nil
    }

    private func applyActivityObservation(
        _ observed: DesktopObserved<[DesktopRuntimeActivity]>,
        revision requestedRevision: UInt64
    ) {
        guard requestedRevision == activityObservationRevision else { return }
        switch observed {
        case let .value(activities):
            latestActivities = activities
            clearActivityFailure()
            snapshot = snapshot?.replacingActivities(activities)
        case .current:
            // Reconnected and nothing changed: the activities shown are current again.
            clearActivityFailure()
        case let .stale(error):
            if error.kind == .daemon {
                // The daemon went away (restart, crash, transport). Reconnecting the Desktop is the
                // job of the connection's owner; this observation resumes on its own once the daemon answers again.
                onDaemonConnectionLost?()
                return
            }
            recordActivityFailure(Self.diagnostic(source: .sessions, error: error), revision: requestedRevision)
        case .gap:
            DesktopLog.runtime.debug("Runtime activity observation reported a gap; the next value replaces it")
        }
    }

    private func clearActivityFailure() {
        activityFailureDiagnostic = nil
        snapshot = snapshot?.replacingSupplementalDiagnostics(
            snapshot?.supplementalDiagnostics.filter { $0.source != .sessions } ?? []
        )
    }

    private func recordActivityFailure(
        _ diagnostic: DesktopRuntimeDiagnostic,
        revision requestedRevision: UInt64
    ) {
        guard requestedRevision == activityObservationRevision else { return }
        activityFailureDiagnostic = diagnostic
        let retainedDiagnostics = snapshot?.supplementalDiagnostics.filter {
            $0.source != .sessions
        } ?? []
        snapshot = snapshot?.replacingSupplementalDiagnostics(
            retainedDiagnostics + [diagnostic]
        )
    }

    private static func diagnostic(
        source: DesktopRuntimeDiagnosticSource,
        error: PresentationError,
        subjectID: String? = nil
    ) -> DesktopRuntimeDiagnostic {
        DesktopRuntimeDiagnostic(
            source: source,
            code: error.technicalCode,
            status: .unavailable,
            subjectID: subjectID
        )
    }
}
