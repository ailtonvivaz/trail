import Foundation
import Observation
import TrailLogging

protocol DesktopPermissionsApplicationReconciling: Sendable {
    func reconcileAndRelaunch(target: DesktopPermissionsTarget) async throws
}

struct DesktopPermissionsApplicationReconciler: DesktopPermissionsApplicationReconciling {
    private let service: any DesktopServicing

    init(service: any DesktopServicing) {
        self.service = service
    }

    func reconcileAndRelaunch(target: DesktopPermissionsTarget) async throws {
        _ = try await service.applications(deviceID: target.deviceID)
        _ = try await service.launchApplication(
            deviceID: target.deviceID,
            applicationID: target.applicationID,
            relaunch: true,
            arguments: []
        )
    }
}

@MainActor
@Observable
final class PermissionsController {
    private(set) var presentationState: PermissionsPresentationState = .inactive
    private(set) var capability: DesktopPermissionsCapability?
    private(set) var catalog: DesktopPermissionsCatalog?
    private(set) var pendingConfirmation: DesktopPermissionIntent?
    private(set) var lastReceipt: DesktopPermissionReceipt?
    private(set) var mutatingRowID: DesktopPermissionRowID?
    private(set) var isResetting = false
    private(set) var isRefreshing = false
    private(set) var reconciliationError: PresentationError?
    var presentedError: PresentationError?

    private let deviceID: String
    private let service: any DesktopPermissionsServicing
    private let applicationReconciler: any DesktopPermissionsApplicationReconciling
    private var target: DesktopPermissionsTarget?
    private var lifecycleRevision: UInt64 = 0
    private var loadTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?
    /// Follows the `permissions` observation of the current target while the tab shows an app.
    private var followTask: Task<Void, Never>?
    private var followGeneration: UInt64 = 0
    private var capabilityTask: Task<Void, Never>?
    /// A pushed reading arrived while a mutation was in flight and was dropped: it may predate the
    /// mutation, so the list is re-read once when the mutation ends.
    private var droppedReadingDuringMutation = false
    /// Counts pushed catalogs applied, so a re-read after a mutation never overwrites a newer push.
    private var appliedPushCount: UInt64 = 0
    private var settleTask: Task<Void, Never>?

    var isMutating: Bool { mutationTask != nil }

    var canReset: Bool {
        guard !isMutating,
              capability?.reset.isUsable == true,
              catalog?.rows.contains(where: \.isConfigurable) == true
        else { return false }
        return true
    }

    init(
        deviceID: String,
        service: any DesktopPermissionsServicing,
        applicationReconciler: any DesktopPermissionsApplicationReconciling
    ) {
        self.deviceID = deviceID
        self.service = service
        self.applicationReconciler = applicationReconciler
    }

    convenience init(
        deviceID: String,
        service: any DesktopServicing & DesktopPermissionsServicing
    ) {
        self.init(
            deviceID: deviceID,
            service: service,
            applicationReconciler: DesktopPermissionsApplicationReconciler(service: service)
        )
    }

    func setTarget(applicationID: String?) {
        let nextTarget = applicationID.map {
            DesktopPermissionsTarget(deviceID: deviceID, applicationID: $0)
        }
        guard nextTarget != target || presentationState == .inactive else { return }

        invalidateInFlightWork()
        target = nextTarget
        capability = nil
        catalog = nil
        pendingConfirmation = nil
        lastReceipt = nil
        reconciliationError = nil
        presentedError = nil

        guard let nextTarget else {
            presentationState = .requiresApplication
            return
        }
        beginLoad(target: nextTarget, revision: lifecycleRevision)
    }

    func requestStatusChange(
        rowID: DesktopPermissionRowID,
        to requestedStatus: DesktopPermissionStatus
    ) {
        guard mutationTask == nil,
              let target,
              let capability,
              capability.set.isUsable,
              let row = catalog?.rows.first(where: { $0.id == rowID }),
              requestedStatus != row.status,
              row.settableStatuses.contains(requestedStatus)
        else { return }

        guard let impact = row.impacts[requestedStatus] else {
            presentInvalidRequest(code: "permissions_missing_change_impact")
            return
        }
        let mutation = DesktopPermissionMutation(
            target: target,
            rowID: row.id,
            kind: row.kind,
            requestedStatus: requestedStatus,
            impact: impact
        )
        let intent = DesktopPermissionIntent.set(mutation)
        if impact == .none {
            beginMutation(intent)
        } else {
            pendingConfirmation = intent
        }
    }

    func requestReset() {
        guard canReset, let target, let catalog else { return }
        let intent = DesktopPermissionIntent.reset(
            target: target,
            impact: Self.resetImpact(for: catalog.rows)
        )
        if intent.impact == .none {
            beginMutation(intent)
        } else {
            pendingConfirmation = intent
        }
    }

    func confirmPendingIntent() {
        guard let intent = pendingConfirmation,
              intent.target == target
        else {
            pendingConfirmation = nil
            return
        }
        pendingConfirmation = nil
        beginMutation(intent)
    }

    func cancelPendingIntent() {
        pendingConfirmation = nil
    }

    func dismissReconciliationError() {
        reconciliationError = nil
    }

    func deactivate() {
        invalidateInFlightWork()
        target = nil
        capability = nil
        catalog = nil
        pendingConfirmation = nil
        lastReceipt = nil
        reconciliationError = nil
        presentedError = nil
        presentationState = .inactive
    }

    func stop() async {
        lifecycleRevision &+= 1
        let loadTask = self.loadTask
        let mutationTask = self.mutationTask
        let followTask = self.followTask
        let settleTask = self.settleTask
        self.loadTask = nil
        self.mutationTask = nil
        self.followTask = nil
        self.settleTask = nil
        followGeneration &+= 1
        droppedReadingDuringMutation = false
        loadTask?.cancel()
        mutationTask?.cancel()
        followTask?.cancel()
        settleTask?.cancel()
        capabilityTask?.cancel()
        capabilityTask = nil
        await loadTask?.value
        await mutationTask?.value
        await followTask?.value
        await settleTask?.value
        target = nil
        capability = nil
        catalog = nil
        pendingConfirmation = nil
        lastReceipt = nil
        mutatingRowID = nil
        isResetting = false
        isRefreshing = false
        reconciliationError = nil
        presentedError = nil
        presentationState = .inactive
    }

    nonisolated static func resetImpact(
        for rows: [DesktopPermissionRow]
    ) -> DesktopPermissionImpact {
        rows.lazy
            .filter { $0.isConfigurable && $0.status != .notDetermined }
            .compactMap { $0.impacts[.notDetermined] }
            .max() ?? .none
    }

    private func invalidateInFlightWork() {
        lifecycleRevision &+= 1
        loadTask?.cancel()
        mutationTask?.cancel()
        followTask?.cancel()
        settleTask?.cancel()
        capabilityTask?.cancel()
        capabilityTask = nil
        loadTask = nil
        mutationTask = nil
        followTask = nil
        settleTask = nil
        followGeneration &+= 1
        droppedReadingDuringMutation = false
        mutatingRowID = nil
        isResetting = false
        isRefreshing = false
    }

    private func beginLoad(target: DesktopPermissionsTarget, revision: UInt64) {
        isRefreshing = true
        if catalog == nil {
            presentationState = .loading
        }
        loadTask = Task { [weak self, service] in
            do {
                let capability = try await service.permissionsCapability(deviceID: target.deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                self.capability = capability

                guard capability.list.isUsable else {
                    let error = Self.capabilityError(
                        operation: capability.list,
                        fallbackCode: "permissions_list_unavailable"
                    )
                    catalog = nil
                    presentationState = .unavailable(error)
                    finishLoad(revision: revision)
                    return
                }

                let catalog = try await service.appPermissions(
                    deviceID: target.deviceID,
                    applicationID: target.applicationID
                )
                try Task.checkCancellation()
                guard self.isCurrent(target: target, revision: revision) else { return }
                self.catalog = catalog
                presentationState = catalog.rows.isEmpty ? .empty : .ready
                finishLoad(revision: revision)
                beginFollow(target: target, revision: revision)
            } catch is CancellationError {
                DesktopLog.application.debug("Permissions load cancelled")
            } catch {
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                let mapped = Self.presentationError(error)
                if catalog == nil {
                    presentationState = .failed(mapped)
                } else {
                    presentationState = catalog?.rows.isEmpty == true ? .empty : .ready
                    presentedError = mapped
                }
                finishLoad(revision: revision)
                DesktopLog.application.error(
                    "Permissions load failed code=\(error: error)"
                )
                // A failed capability read is retried by the next reading of the topic (see `receive`).
                if capability == nil || capability?.list.isUsable == true {
                    beginFollow(target: target, revision: revision)
                }
            }
        }
    }

    // MARK: - Following the daemon

    /// Starts following the target's `permissions` observation unless it is already followed.
    /// Pushed catalogs replace the list in place; the follow ends with the target (tab hidden,
    /// another app, `deactivate`, `stop`).
    private func beginFollow(target: DesktopPermissionsTarget, revision: UInt64) {
        guard isCurrent(target: target, revision: revision), followTask == nil else { return }
        followGeneration &+= 1
        let generation = followGeneration
        followTask = Task { [weak self, service] in
            let observation = await service.observeAppPermissions(
                deviceID: target.deviceID,
                applicationID: target.applicationID
            )
            do {
                for try await observed in observation {
                    guard let self else { return }
                    self.receive(observed, target: target, generation: generation)
                }
                DesktopLog.application.debug(
                    "Permissions observation finished application=\(target.applicationID, privacy: .hash)"
                )
            } catch is CancellationError {
                DesktopLog.application.debug("Permissions observation cancelled")
            } catch {
                DesktopLog.application.debug(
                    "Permissions observation ended application=\(target.applicationID, privacy: .hash) code=\(error: error)"
                )
            }
            self?.finishFollow(generation: generation)
        }
    }

    private func finishFollow(generation: UInt64) {
        guard generation == followGeneration else { return }
        followTask = nil
    }

    private func receive(
        _ observed: DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>,
        target: DesktopPermissionsTarget,
        generation: UInt64
    ) {
        guard generation == followGeneration, self.target == target else { return }
        switch observed {
        case let .value(reading):
            guard mutationTask == nil else {
                // The reading may have been taken before the mutation landed: the mutation's own
                // result is the truth until it ends, then the list is re-read once.
                droppedReadingDuringMutation = true
                DesktopLog.application.debug(
                    "Permissions reading dropped during a mutation application=\(target.applicationID, privacy: .hash)"
                )
                return
            }
            switch reading {
            case let .success(pushed):
                appliedPushCount &+= 1
                catalog = pushed
                presentationState = pushed.rows.isEmpty ? .empty : .ready
                if capability == nil { beginCapabilityRead(target: target) }
            case let .failure(error):
                let mapped = Self.presentationError(error)
                if catalog == nil, !isRefreshing {
                    presentationState = .failed(mapped)
                }
                DesktopLog.application.debug(
                    "Permissions reading unavailable; keeping the last list application=\(target.applicationID, privacy: .hash) code=\(error: mapped)"
                )
            }
        case let .stale(error):
            DesktopLog.application.debug(
                "Permissions observation stale while the client reconnects; keeping the last list code=\(error: error)"
            )
        case .current, .gap:
            break
        }
    }

    /// Re-reads the capability the first load could not get; the topic delivering again is the cue.
    private func beginCapabilityRead(target: DesktopPermissionsTarget) {
        guard capabilityTask == nil else { return }
        let revision = lifecycleRevision
        capabilityTask = Task { [weak self, service] in
            do {
                let read = try await service.permissionsCapability(deviceID: target.deviceID)
                try Task.checkCancellation()
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                self.capabilityTask = nil
                self.capability = read
            } catch {
                DesktopLog.application.debug(
                    "Permissions capability re-read failed; the next reading retries code=\(error: error)"
                )
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                self.capabilityTask = nil
            }
        }
    }

    /// One finite read after a mutation that dropped a pushed reading. Applied only when no newer
    /// push and no other mutation arrived meanwhile.
    private func beginSettleRead(target: DesktopPermissionsTarget, revision: UInt64) {
        settleTask?.cancel()
        let pushCount = appliedPushCount
        settleTask = Task { [weak self, service] in
            do {
                let settled = try await service.appPermissions(
                    deviceID: target.deviceID,
                    applicationID: target.applicationID
                )
                try Task.checkCancellation()
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                self.settleTask = nil
                guard self.mutationTask == nil, self.appliedPushCount == pushCount else {
                    DesktopLog.application.debug(
                        "Permissions re-read after mutation superseded application=\(target.applicationID, privacy: .hash)"
                    )
                    return
                }
                self.catalog = settled
                self.presentationState = settled.rows.isEmpty ? .empty : .ready
            } catch is CancellationError {
                DesktopLog.application.debug("Permissions re-read after mutation cancelled")
            } catch {
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                self.settleTask = nil
                DesktopLog.application.debug(
                    "Permissions re-read after mutation failed; keeping the mutation result code=\(error: error)"
                )
            }
        }
    }

    private func finishLoad(revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        isRefreshing = false
        loadTask = nil
    }

    private func beginMutation(_ intent: DesktopPermissionIntent) {
        guard mutationTask == nil,
              intent.target == target,
              capabilityAllows(intent)
        else { return }

        let revision = lifecycleRevision
        lastReceipt = nil
        reconciliationError = nil
        switch intent {
        case let .set(mutation):
            mutatingRowID = mutation.rowID
        case .reset:
            isResetting = true
        }

        mutationTask = Task { [weak self, service, applicationReconciler] in
            do {
                let updatedCatalog: DesktopPermissionsCatalog
                switch intent {
                case let .set(mutation):
                    updatedCatalog = try await service.setAppPermission(
                        deviceID: mutation.target.deviceID,
                        applicationID: mutation.target.applicationID,
                        kind: mutation.kind,
                        status: mutation.requestedStatus
                    )
                    guard updatedCatalog.rows.first(where: { $0.id == mutation.rowID })?.status
                        == mutation.requestedStatus
                    else {
                        throw DesktopPermissionsServiceError.invalidResponse(
                            "permissions_set_not_confirmed"
                        )
                    }
                case let .reset(target, _):
                    updatedCatalog = try await service.resetAppPermissions(
                        deviceID: target.deviceID,
                        applicationID: target.applicationID
                    )
                }

                try Task.checkCancellation()
                guard let self, self.isCurrent(target: intent.target, revision: revision) else {
                    return
                }
                catalog = updatedCatalog
                presentationState = updatedCatalog.rows.isEmpty ? .empty : .ready
                lastReceipt = Self.receipt(for: intent, catalog: updatedCatalog)
                finishMutationIndicators(revision: revision)

                if intent.impact == .appRestart {
                    do {
                        try await applicationReconciler.reconcileAndRelaunch(target: intent.target)
                        try Task.checkCancellation()
                    } catch is CancellationError {
                        DesktopLog.application.debug("Permissions application reconciliation cancelled")
                    } catch {
                        guard self.isCurrent(target: intent.target, revision: revision) else { return }
                        let mapped = Self.presentationError(error)
                        reconciliationError = mapped
                        DesktopLog.application.error(
                            "Permissions changed but application relaunch failed code=\(error: error)"
                        )
                    }
                }
                completeMutation(revision: revision)
            } catch is CancellationError {
                DesktopLog.application.debug("Permissions mutation cancelled")
            } catch {
                guard let self, self.isCurrent(target: intent.target, revision: revision) else {
                    return
                }
                let mapped = Self.presentationError(error)
                presentedError = mapped
                finishMutationIndicators(revision: revision)
                completeMutation(revision: revision)
                DesktopLog.application.error(
                    "Permissions mutation failed code=\(error: error)"
                )
            }
        }
    }

    private func capabilityAllows(_ intent: DesktopPermissionIntent) -> Bool {
        switch intent {
        case .set: capability?.set.isUsable == true
        case .reset: capability?.reset.isUsable == true
        }
    }

    private func finishMutationIndicators(revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        mutatingRowID = nil
        isResetting = false
    }

    private func completeMutation(revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        mutationTask = nil
        if droppedReadingDuringMutation, let target {
            droppedReadingDuringMutation = false
            beginSettleRead(target: target, revision: revision)
        }
    }

    private func isCurrent(target: DesktopPermissionsTarget, revision: UInt64) -> Bool {
        self.target == target && lifecycleRevision == revision
    }

    private func presentInvalidRequest(code: String) {
        let error = PresentationError(
            kind: .invalidRequest,
            localizationKey: "error.invalid_request",
            technicalCode: code,
            retryable: false
        )
        presentedError = error
    }

    private static func capabilityError(
        operation: DesktopPermissionsOperationAvailability,
        fallbackCode: String
    ) -> PresentationError {
        PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: operation.diagnostic?.code ?? fallbackCode,
            retryable: true
        )
    }

    private static func presentationError(_ error: any Error) -> PresentationError {
        if let serviceError = error as? DesktopPermissionsServiceError {
            return PresentationError(
                kind: .unexpected,
                localizationKey: "error.unexpected",
                technicalCode: serviceError.technicalCode,
                retryable: true
            )
        }
        return PresentationError.map(error)
    }

    private static func receipt(
        for intent: DesktopPermissionIntent,
        catalog: DesktopPermissionsCatalog
    ) -> DesktopPermissionReceipt {
        let kind: DesktopPermissionReceiptKind = switch intent {
        case let .set(mutation): .set(
            rowID: mutation.rowID,
            status: mutation.requestedStatus
        )
        case .reset: .reset
        }
        return DesktopPermissionReceipt(
            target: intent.target,
            kind: kind,
            catalogGeneration: catalog.generation,
            impact: intent.impact
        )
    }
}
