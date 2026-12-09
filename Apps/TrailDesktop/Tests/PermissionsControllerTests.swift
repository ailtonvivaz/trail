import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Permissions controller")
struct PermissionsControllerTests {
    @MainActor
    @Test("No application selected stays local")
    func requiresApplicationWithoutCallingService() async {
        let service = PermissionsServiceSpy()
        let reconciler = PermissionsReconcilerSpy()
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: reconciler
        )

        controller.setTarget(applicationID: nil)

        #expect(controller.presentationState == .requiresApplication)
        #expect(await service.snapshot().capabilityCalls == 0)
        #expect(await service.snapshot().listApplications.isEmpty)
    }

    @MainActor
    @Test("List availability does not inherit Set or Reset availability")
    func capabilityOperationsAreIndependent() async {
        let service = PermissionsServiceSpy(
            capability: makeCapability(list: .unavailable, set: .ready, reset: .degraded)
        )
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { if case .unavailable = controller.presentationState { true } else { false } })
        #expect(controller.capability?.set.status == .ready)
        #expect(controller.capability?.reset.status == .degraded)
        #expect(await service.snapshot().listApplications.isEmpty)
        await controller.stop()
    }

    @MainActor
    @Test("Set publishes only the catalog confirmed by the service")
    func setHasNoOptimisticSuccess() async {
        let gate = PermissionsGate()
        let initial = catalog(applicationID: "app.one", status: .denied)
        let updated = catalog(applicationID: "app.one", generation: 2, status: .granted)
        let service = PermissionsServiceSpy(catalogs: ["app.one": initial], setResult: updated)
        await service.blockSet(with: gate)
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        let rowID = DesktopPermissionRowID.canonical(.camera)
        controller.requestStatusChange(rowID: rowID, to: .granted)
        #expect(await eventually { await service.snapshot().setRequests.count == 1 })

        #expect(controller.catalog?.rows.first?.status == .denied)
        #expect(controller.lastReceipt == nil)
        #expect(controller.mutatingRowID == rowID)

        await gate.open()
        #expect(await eventually { controller.catalog?.rows.first?.status == .granted })
        #expect(controller.lastReceipt?.catalogGeneration == 2)
        #expect(controller.mutatingRowID == nil)
        await controller.stop()
    }

    @MainActor
    @Test("Impact requires confirmation and relaunch failure stays separate from mutation success")
    func confirmsImpactAndPreservesReceiptWhenRelaunchFails() async {
        let initial = catalog(
            applicationID: "app.one",
            status: .denied,
            impacts: [.granted: .appRestart]
        )
        let updated = catalog(
            applicationID: "app.one",
            generation: 2,
            status: .granted,
            impacts: [.denied: .appRestart]
        )
        let service = PermissionsServiceSpy(catalogs: ["app.one": initial], setResult: updated)
        let reconciler = PermissionsReconcilerSpy(error: PermissionTestError.relaunch)
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: reconciler
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        controller.requestStatusChange(rowID: .canonical(.camera), to: .granted)

        #expect(controller.pendingConfirmation?.impact == .appRestart)
        #expect(await service.snapshot().setRequests.isEmpty)
        controller.confirmPendingIntent()

        #expect(await eventually { controller.reconciliationError != nil })
        #expect(controller.catalog?.rows.first?.status == .granted)
        #expect(controller.lastReceipt?.impact == .appRestart)
        #expect(await reconciler.targets() == [DesktopPermissionsTarget(
            deviceID: "ios:one",
            applicationID: "app.one"
        )])
        await controller.stop()
    }

    @MainActor
    @Test("SpringBoard impact requires confirmation without inventing a platform restart")
    func confirmsSpringboardImpactWithoutPlatformFallback() async {
        let initial = catalog(
            applicationID: "app.one",
            status: .denied,
            impacts: [.granted: .springboardRestart]
        )
        let updated = catalog(
            applicationID: "app.one",
            generation: 2,
            status: .granted
        )
        let service = PermissionsServiceSpy(catalogs: ["app.one": initial], setResult: updated)
        let reconciler = PermissionsReconcilerSpy()
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: reconciler
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        controller.requestStatusChange(rowID: .canonical(.camera), to: .granted)

        #expect(controller.pendingConfirmation?.impact == .springboardRestart)
        #expect(await service.snapshot().setRequests.isEmpty)
        controller.confirmPendingIntent()

        #expect(await eventually { controller.lastReceipt?.impact == .springboardRestart })
        #expect(controller.catalog?.rows.first?.status == .granted)
        #expect(await reconciler.targets().isEmpty)
        await controller.stop()
    }

    @MainActor
    @Test("Statuses absent from the catalog are never sent")
    func rejectsStatusOutsideSettableStatuses() async {
        let service = PermissionsServiceSpy(
            catalogs: [
                "app.one": catalog(
                    applicationID: "app.one",
                    status: .denied,
                    settableStatuses: [.denied, .granted]
                ),
            ]
        )
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        controller.requestStatusChange(rowID: .canonical(.camera), to: .grantedAlways)

        #expect(controller.pendingConfirmation == nil)
        #expect(await service.snapshot().setRequests.isEmpty)
        #expect(controller.catalog?.rows.first?.status == .denied)
        await controller.stop()
    }

    @MainActor
    @Test("A target change rejects a late mutation result")
    func targetGenerationRejectsStaleMutation() async {
        let gate = PermissionsGate()
        let first = catalog(applicationID: "app.one", status: .denied)
        let late = catalog(applicationID: "app.one", generation: 2, status: .granted)
        let second = catalog(applicationID: "app.two", status: .notDetermined)
        let service = PermissionsServiceSpy(
            catalogs: ["app.one": first, "app.two": second],
            setResult: late
        )
        await service.blockSet(with: gate)
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.catalog?.target.applicationID == "app.one" })
        controller.requestStatusChange(rowID: .canonical(.camera), to: .granted)
        #expect(await eventually { await service.snapshot().setRequests.count == 1 })

        controller.setTarget(applicationID: "app.two")
        #expect(await eventually { controller.catalog?.target.applicationID == "app.two" })
        await gate.open()
        await Task.yield()

        #expect(controller.catalog?.target.applicationID == "app.two")
        #expect(controller.catalog?.rows.first?.status == .notDetermined)
        #expect(controller.lastReceipt == nil)
        await controller.stop()
    }

    @MainActor
    @Test("Degraded Reset remains available and publishes its final observed catalog")
    func degradedResetUsesObservedCatalog() async {
        let initial = catalog(
            applicationID: "app.one",
            status: .denied,
            impacts: [.notDetermined: .appRestart]
        )
        let final = catalog(
            applicationID: "app.one",
            generation: 2,
            status: .unknown,
            impacts: [.notDetermined: .appRestart]
        )
        let service = PermissionsServiceSpy(
            capability: makeCapability(list: .ready, set: .ready, reset: .degraded),
            catalogs: ["app.one": initial],
            resetResult: final
        )
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        #expect(controller.canReset)
        controller.requestReset()
        #expect(controller.pendingConfirmation?.impact == .appRestart)
        controller.confirmPendingIntent()

        #expect(await eventually { controller.lastReceipt?.kind == .reset })
        #expect(controller.catalog?.rows.first?.status == .unknown)
        #expect(await service.snapshot().resetApplications == ["app.one"])
        await controller.stop()
    }

    @MainActor
    @Test("A pushed catalog updates the list in place")
    func pushedCatalogUpdatesList() async {
        let service = PermissionsServiceSpy(
            catalogs: ["app.one": catalog(applicationID: "app.one", status: .denied)]
        )
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        #expect(await eventually { await service.observationCount() == 1 })

        await service.push(catalog(applicationID: "app.one", generation: 2, status: .granted))

        #expect(await eventually { controller.catalog?.rows.first?.status == .granted })
        #expect(controller.catalog?.generation == 2)
        #expect(controller.presentationState == .ready)
        #expect(await service.snapshot().listApplications == ["app.one"])
        await controller.stop()
    }

    @MainActor
    @Test("A pushed reading during a mutation does not clobber its result")
    func pushedReadingDuringMutationIsDropped() async {
        let gate = PermissionsGate()
        let initial = catalog(applicationID: "app.one", status: .denied)
        let updated = catalog(applicationID: "app.one", generation: 2, status: .granted)
        let service = PermissionsServiceSpy(catalogs: ["app.one": initial], setResult: updated)
        await service.blockSet(with: gate)
        let controller = PermissionsController(
            deviceID: "ios:one",
            service: service,
            applicationReconciler: PermissionsReconcilerSpy()
        )

        controller.setTarget(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })
        #expect(await eventually { await service.observationCount() == 1 })
        controller.requestStatusChange(rowID: .canonical(.camera), to: .granted)
        #expect(await eventually { await service.snapshot().setRequests.count == 1 })

        // Taken before the mutation landed: must not replace the list nor the mutation's result.
        await service.push(catalog(applicationID: "app.one", status: .notDetermined))
        // Let the follow loop (MainActor) consume the pushed reading while the mutation is gated.
        for _ in 0..<1_000 { await Task.yield() }
        #expect(controller.catalog?.rows.first?.status == .denied)

        await gate.open()
        #expect(await eventually { controller.lastReceipt?.catalogGeneration == 2 })
        // The dropped reading is replaced by one re-read once the mutation ended.
        #expect(await eventually { await service.snapshot().listApplications.count == 2 })
        for _ in 0..<100 { await Task.yield() }
        #expect(controller.catalog?.rows.first?.status == .granted)
        #expect(controller.lastReceipt != nil)
        await controller.stop()
    }
}

private actor PermissionsGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor PermissionsServiceSpy: DesktopPermissionsServicing {
    struct Snapshot: Sendable {
        let capabilityCalls: Int
        let listApplications: [String]
        let setRequests: [(String, DesktopPermissionKind, DesktopPermissionStatus)]
        let resetApplications: [String]
    }

    private let configuredCapability: DesktopPermissionsCapability
    private var catalogs: [String: DesktopPermissionsCatalog]
    private let setResult: DesktopPermissionsCatalog?
    private let resetResult: DesktopPermissionsCatalog?
    private var setGate: PermissionsGate?
    private var capabilityCalls = 0
    private var listApplications: [String] = []
    private var setRequests: [(String, DesktopPermissionKind, DesktopPermissionStatus)] = []
    private var resetApplications: [String] = []
    private var observations: [AsyncThrowingStream<
        DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>,
        any Error
    >.Continuation] = []

    init(
        capability: DesktopPermissionsCapability = makeCapability(),
        catalogs: [String: DesktopPermissionsCatalog] = ["app.one": catalog(applicationID: "app.one")],
        setResult: DesktopPermissionsCatalog? = nil,
        resetResult: DesktopPermissionsCatalog? = nil
    ) {
        configuredCapability = capability
        self.catalogs = catalogs
        self.setResult = setResult
        self.resetResult = resetResult
    }

    func blockSet(with gate: PermissionsGate) {
        setGate = gate
    }

    func permissionsCapability(deviceID _: String) async throws -> DesktopPermissionsCapability {
        capabilityCalls += 1
        return configuredCapability
    }

    func appPermissions(
        deviceID _: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog {
        listApplications.append(applicationID)
        guard let result = catalogs[applicationID] else { throw PermissionTestError.missingCatalog }
        return result
    }

    func setAppPermission(
        deviceID _: String,
        applicationID: String,
        kind: DesktopPermissionKind,
        status: DesktopPermissionStatus
    ) async throws -> DesktopPermissionsCatalog {
        setRequests.append((applicationID, kind, status))
        if let setGate { await setGate.wait() }
        guard let setResult else { throw PermissionTestError.missingCatalog }
        catalogs[applicationID] = setResult
        return setResult
    }

    func resetAppPermissions(
        deviceID _: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog {
        resetApplications.append(applicationID)
        guard let resetResult else { throw PermissionTestError.missingCatalog }
        catalogs[applicationID] = resetResult
        return resetResult
    }

    /// Stays open until the controller cancels it; tests push readings with `push`.
    func observeAppPermissions(
        deviceID _: String,
        applicationID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>,
            any Error
        >.makeStream()
        observations.append(continuation)
        return stream
    }

    func push(_ catalog: DesktopPermissionsCatalog) {
        for continuation in observations {
            continuation.yield(.value(.success(catalog)))
        }
    }

    func observationCount() -> Int { observations.count }

    func snapshot() -> Snapshot {
        Snapshot(
            capabilityCalls: capabilityCalls,
            listApplications: listApplications,
            setRequests: setRequests,
            resetApplications: resetApplications
        )
    }
}

private actor PermissionsReconcilerSpy: DesktopPermissionsApplicationReconciling {
    private let error: PermissionTestError?
    private var reconciledTargets: [DesktopPermissionsTarget] = []

    init(error: PermissionTestError? = nil) {
        self.error = error
    }

    func reconcileAndRelaunch(target: DesktopPermissionsTarget) async throws {
        reconciledTargets.append(target)
        if let error { throw error }
    }

    func targets() -> [DesktopPermissionsTarget] { reconciledTargets }
}

private enum PermissionTestError: Error, Sendable {
    case missingCatalog
    case relaunch
}

private func makeCapability(
    list: DesktopPermissionsOperationStatus = .ready,
    set: DesktopPermissionsOperationStatus = .ready,
    reset: DesktopPermissionsOperationStatus = .ready
) -> DesktopPermissionsCapability {
    DesktopPermissionsCapability(
        list: .init(status: list, diagnostic: nil),
        set: .init(status: set, diagnostic: nil),
        reset: .init(status: reset, diagnostic: nil)
    )
}

private func catalog(
    applicationID: String,
    generation: UInt64 = 1,
    status: DesktopPermissionStatus = .denied,
    settableStatuses: [DesktopPermissionStatus] = [.notDetermined, .denied, .granted],
    impacts: [DesktopPermissionStatus: DesktopPermissionImpact] = [
        .notDetermined: .none,
        .denied: .none,
        .granted: .none,
    ]
) -> DesktopPermissionsCatalog {
    DesktopPermissionsCatalog(
        target: DesktopPermissionsTarget(deviceID: "ios:one", applicationID: applicationID),
        sessionID: "session-\(applicationID)",
        generation: generation,
        rows: [
            DesktopPermissionRow(
                id: .canonical(.camera),
                kind: .camera,
                status: status,
                settableStatuses: settableStatuses,
                nativeIdentifiers: ["camera.native"],
                impacts: impacts
            ),
        ]
    )
}

@MainActor
private func eventually(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
