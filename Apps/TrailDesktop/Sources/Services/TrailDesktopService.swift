import Foundation
import TrailAppUI
import TrailClient
import TrailMedia
import TrailMirror

protocol DesktopLogsServicing: Sendable {
    func logsCapability(deviceID: String) async throws -> DesktopLogsCapability
    func logBackfill(deviceID: String, applicationID: String) async throws -> DesktopLogBackfill
    func followLogs(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopLogFollowSubscription
    /// Writes the iPhone's own `.logarchive` into `directory` (tens of seconds, hundreds of MB).
    func exportLogArchive(deviceID: String, directory: URL) async throws -> DesktopLogArchiveExport
}

extension DesktopLogsServicing {
    /// Only the Trail-backed service exports; a stand-in has no archive.
    func exportLogArchive(deviceID: String, directory: URL) async throws -> DesktopLogArchiveExport {
        throw CancellationError()
    }
}

protocol DesktopPerceptionServicing: Sendable {
    /// The perception tree of `applicationID`: the current reading, then every change. The daemon
    /// reads it every `intervalMilliseconds` (clamped to 250...2000) while anyone observes it with
    /// the same parameters; the client reconnects and resubscribes on its own. A tree that cannot
    /// be read (app in the background, device off) is an unavailable reading, not the stream's end.
    func observePerception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error>
}

/// One reading of a perception observation: the tree, or why there is none right now.
enum DesktopPerceptionReading: Sendable {
    case available(DesktopPerceptionSnapshot)
    case unavailable(PresentationError)
}

/// A foldable's 3D model as the daemon resolves and serves it: the Desktop never
/// reads Xcode itself; it only draws what the daemon hands it.
protocol DesktopDeviceModelServicing: Sendable {
    /// The local file of the device's 3D model, nil when there is none (the mirror stays 2D).
    func deviceModel(deviceID: String) async throws -> URL?
}

extension DesktopServicing {
    func sendPush(deviceID _: String, applicationID _: String, payload _: Data) async throws -> SimulatedPushReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "This service cannot send push notifications.")
    }

    /// Services without the observation channel: one listing, then the end. Never a timer.
    func observeApplications(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopApplicationInventory, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(.success(try await service.applications(deviceID: deviceID))))
                } catch {
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

extension DesktopServicing {
    /// Services without the observation channel: one reading, then the end. Never a timer: the
    /// daemon owns the cadence.
    func observeScreenGeometry(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<MirrorScreenGeometry, PresentationError>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(.success(try await service.screenInfo(deviceID: deviceID))))
                } catch is CancellationError {
                    DesktopLog.stream.debug("Finite screen geometry read cancelled")
                } catch {
                    DesktopLog.stream.debug("Finite screen geometry read failed code=\(error: error)")
                    continuation.yield(.value(.failure(PresentationError.map(error))))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

/// One Session probe the daemon pushed (`deviceLock` topic): the probe, or why it failed this time.
typealias DesktopDeviceProbeReading = Result<DesktopDeviceProbe, any Error>

protocol DesktopServicing:
    MirrorStreamOpening,
    DesktopRuntimeOperabilityServicing,
    FoldDeviceServicing,
    DesktopDeviceModelServicing,
    DeviceFrameServicing,
    DesktopLogsServicing,
    DesktopPerceptionServicing,
    DesktopAccessibilityServicing,
    DesktopPermissionsServicing,
    DesktopBiometricsServicing,
    DesktopAppDataServicing,
    DesktopDeepLinksServicing,
    DesktopPerformanceServicing,
    DesktopLocationServicing,
    DesktopNetworkServicing,
    DesktopCameraServicing,
    DesktopHostCameraServicing,
    DesktopMicrophoneServicing,
    DesktopProtectedScreenServicing,
    DesktopSimulatorServicesServicing,
    DesktopRegionalServicing,
    RotationLockServicing,
    SoundOutputServicing,
    DesktopCrashesServicing,
    DesktopApplicationInventoryServicing,
    DesktopScreenReaderServicing,
    DevicePresenceServicing,
    DesktopScenarioServicing,
    Sendable
{
    func sendPush(deviceID: String, applicationID: String, payload: Data) async throws -> SimulatedPushReceipt
    func ensureDaemon() async throws -> DesktopDaemonIdentity
    func finishObservationsForExit() async
    /// A setup window closing can release an idle daemon, never another client's work.
    func retireDaemonIfIdle(bootID: String) async throws -> Bool
    /// Stops this build's daemon (the CLI's `trail daemon stop`), with `shuttingDownDevices` its
    /// started devices first (`--shutdown-devices`); never starts one. `onProgress` receives the
    /// names of the devices still shutting down. A device that fails to shut down throws a
    /// `TrailClientError` whose `failedDevice` details name it, with the daemon still up.
    func shutdownDaemon(
        shuttingDownDevices: Bool,
        onProgress: @escaping @Sendable (_ shuttingDown: [String]) -> Void
    ) async throws
    func devices() async throws -> [DesktopDevice]
    func startDevice(deviceID: String) async throws -> DesktopDevice
    func stopDevice(deviceID: String) async throws -> DesktopDevice
    /// Reboots the device; a stopped device is only started.
    func restartDevice(deviceID: String) async throws -> DesktopDevice
    /// Asks the other Trail on this Mac that drives the device to let it go.
    func takeOverDevice(deviceID: String) async throws
    /// Takes a physical device the Mac does not reach off the list of known devices.
    func forgetDevice(deviceID: String) async throws
    /// Deletes a virtual device (simulator, emulator) from the Mac; the daemon shuts it down first when it is on.
    func deleteDevice(deviceID: String) async throws
    /// Asks Trail to use a physical device: the daemon opens its Session and keeps it until
    /// `releaseDevice`. Waits for in use or failed; the state itself arrives by the devices topic.
    func useDevice(deviceID: String) async throws
    /// Stops using a physical device: the daemon ends its whole Session (an agent's or the CLI's
    /// leases end with an explicit error) and forgets the request.
    func releaseDevice(deviceID: String) async throws
    func probe(deviceID: String) async throws -> DesktopDeviceProbe
    /// The same probe pushed by the daemon (`deviceLock` topic, read there once a second): the
    /// current reading, then every change, while the caller follows the device's lock. The client
    /// below reconnects and resubscribes on its own; a failed probe is a value, not the end.
    func observeDeviceLock(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceProbeReading>, any Error>
    func showDevice(deviceID: String) async throws
    func applications(deviceID: String) async throws -> DesktopApplicationInventory
    /// The installed applications the daemon pushes (`applications` topic): the current list, then
    /// every install, update or removal, by anyone. A failed reading is a value, not the end.
    func observeApplications(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopApplicationInventory, any Error>>, any Error>
    func applicationContext(deviceID: String) async throws -> DesktopApplicationContext
    /// The device's application context: the current value, then every change. The client below
    /// reconnects and resubscribes on its own.
    func observeApplicationContext(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopApplicationContext>, any Error>
    func applicationIcon(
        deviceID: String,
        applicationID: String,
        revisionHint: String?
    ) async throws -> DesktopApplicationIconLoadResult
    func selectApplication(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt
    func installApplication(deviceID: String, artifactURL: URL) async throws -> DesktopApplicationReceipt
    func uninstallApplication(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt
    func launchApplication(deviceID: String, applicationID: String?, relaunch: Bool, arguments: [String]) async throws -> DesktopApplicationReceipt
    func activateApplication(deviceID: String, applicationID: String?) async throws -> DesktopApplicationReceipt
    func terminateApplication(deviceID: String, applicationID: String?) async throws -> DesktopApplicationReceipt
    func resetApplication(deviceID: String, applicationID: String?) async throws -> DesktopApplicationReceipt
    func openURL(deviceID: String, url: URL) async throws -> DesktopApplicationReceipt
    func screenInfo(deviceID: String) async throws -> MirrorScreenGeometry
    /// The screen geometry the daemon pushes (`screenGeometry` topic): the current reading, then
    /// every turn or fold, whoever made it (the CLI, the MCP, the Simulator or Emulator window, the
    /// guest). A reading that cannot be had is a `.failure` element, not the end.
    func observeScreenGeometry(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<MirrorScreenGeometry, PresentationError>>, any Error>
    func resolveDeviceFrame(deviceID: String) async throws -> MirrorDeviceFrame
    func screenshot(deviceID: String) async throws -> DesktopScreenshot
    /// Captures an image of `applicationID` (the one selected) into the daemon's gallery and reads
    /// it back.
    func captureImage(deviceID: String, applicationID: String?, fullPage: Bool) async throws -> DesktopScreenshot
    func tap(deviceID: String, point: CGPoint) async throws -> DesktopInputReceipt
    func swipe(deviceID: String, from: CGPoint, to: CGPoint) async throws -> DesktopInputReceipt
    func type(deviceID: String, text: String) async throws -> DesktopInputReceipt
    func pressKey(deviceID: String, key: InputKey) async throws -> DesktopInputReceipt
    func home(deviceID: String) async throws -> DesktopInputReceipt
    func back(deviceID: String) async throws -> DesktopInputReceipt
    func appSwitcher(deviceID: String) async throws -> DesktopInputReceipt
    func shake(deviceID: String) async throws -> DesktopInputReceipt
    func openScreenStream(deviceID: String) async throws -> ScreenStream
    /// Watches the screen of a Session held on this Mac (by this daemon or relayed from another
    /// Trail on this Mac), read-only. Never starts, replaces or stops the holding daemon.
    func watchScreenStream(deviceID: String) async throws -> ScreenStream
}

actor TrailDesktopService: DesktopServicing {
    func sendPush(deviceID: String, applicationID: String, payload: Data) async throws -> SimulatedPushReceipt {
        try await client.sendPush(deviceID: deviceID, applicationID: applicationID, payload: payload)
    }

    let client: TrailClient

    init(client: TrailClient = TrailClient(clientKind: .desktop, clientName: DesktopWorktree.clientName)) {
        self.client = client
    }

    func daemonStatus() async -> DaemonPresentationState {
        switch await client.daemonStatus() {
        case .stopped:
            return .idle
        case let .running(daemon):
            return .running(Self.daemon(daemon))
        case .indeterminate:
            return .failed(PresentationError(
                kind: .daemon,
                localizationKey: "error.daemon_unavailable",
                technicalCode: "daemon_status_indeterminate",
                retryable: true
            ))
        }
    }

    func ensureDaemon() async throws -> DesktopDaemonIdentity {
        Self.daemon(try await client.ensureDaemon())
    }

    func finishObservationsForExit() async {
        await client.finishObservationsForExit()
    }

    func retireDaemonIfIdle(bootID: String) async throws -> Bool {
        try await client.retireDaemonIfIdle(bootID: bootID)
    }

    func shutdownDaemon(
        shuttingDownDevices: Bool,
        onProgress: @escaping @Sendable ([String]) -> Void
    ) async throws {
        let result = shuttingDownDevices
            ? try await client.shutdownDaemonAndDevices(onProgress: onProgress)
            : try await client.shutdownDaemon()
        if result == nil {
            DesktopLog.runtime.debug("Daemon shutdown found no running daemon")
        }
    }

    func devices() async throws -> [DesktopDevice] {
        try await deviceCatalog().devices
    }

    func daemonHealth() async throws -> DesktopDaemonHealth? {
        guard let health = try await client.daemonHealth() else { return nil }
        return DesktopDaemonHealth(
            bootID: health.daemonBootID,
            adapters: health.adapters.map { adapter in
                DesktopDaemonAdapterHealth(
                    adapterID: adapter.adapterID,
                    status: Self.runtimeStatus(adapter.status),
                    diagnosticCode: adapter.diagnostic?.code
                )
            }
        )
    }

    func observeHostReadiness() async -> AsyncThrowingStream<DesktopObserved<DesktopHostReadiness>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<HostReadinessReport>.hostReadiness),
            topic: "hostReadiness"
        ) { Self.hostReadiness($0) }
    }

    nonisolated static func hostReadiness(_ report: HostReadinessReport) -> DesktopHostReadiness {
        DesktopHostReadiness(
            canUseTrail: report.canUseTrail,
            probes: report.probes.map { probe in
                DesktopHostReadinessProbe(
                    adapterID: probe.adapterID,
                    platform: probe.platform == .ios ? .iOS : .android,
                    status: Self.hostReadinessStatus(probe.status),
                    availableDeviceCount: probe.availableDeviceCount,
                    diagnosticCode: probe.diagnostic?.code,
                    setupReason: probe.setupReason.map(Self.platformSetupReason),
                    diagnosticMessage: probe.diagnostic?.message,
                    toolchain: probe.toolchain.map { toolchain in
                        DesktopHostToolchainEvidence(
                            selection: toolchain.selection,
                            path: toolchain.path,
                            version: toolchain.version,
                            build: toolchain.build,
                            payloadSkew: toolchain.payloadSkew.map { skew in
                                DesktopHostToolchainPayloadSkew(
                                    installedVersion: skew.installedVersion,
                                    repairCommand: skew.repairCommand
                                )
                            },
                            selectedVersion: toolchain.selectedVersion,
                            selectedPath: toolchain.selectedPath
                        )
                    },
                    shellFrameAdvisories: probe.shellFrameAdvisories
                        .filter(\.needsAttention)
                        .map { advisory in
                            DesktopShellFrameAdvisory(
                                deviceID: advisory.deviceID,
                                hardwareModel: advisory.hardwareModel,
                                stateCode: advisory.state.rawValue,
                                canRepair: advisory.repair != nil,
                                trailShowsFrame: advisory.trailShowsFrame
                            )
                        },
                    isPhysical: probe.environment == .physical,
                    attentionCheckCodes: probe.hostChecks.filter { $0.status != .passed }.map(\.code),
                    physicalDevices: probe.physicalDevices.map { device in
                        DesktopPhysicalDeviceReadiness(
                            deviceID: device.deviceID,
                            name: device.name,
                            checks: device.checks.map { check in
                                DesktopReadinessCheck(code: check.code, status: .init(check.status))
                            }
                        )
                    }
                )
            },
            configurationRequired: report.configurationRequired
        )
    }

    func observeDeviceCatalog() async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceCatalog>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<DeviceList>.devices),
            topic: "devices"
        ) { Self.catalog($0) }
    }

    /// Maps one topic of the client's shared observation connection to Desktop models, in order.
    /// The markers are translated once, in `AppObservation` (shared with the mobile app); the
    /// Desktop only turns the client error of `stale` into its own presentation.
    nonisolated static func desktopObservation<Wire: Sendable, Value: Sendable>(
        _ upstream: AsyncThrowingStream<TrailObserved<Wire>, any Error>,
        topic: String,
        map: @escaping @Sendable (Wire) -> Value
    ) -> AsyncThrowingStream<DesktopObserved<Value>, any Error> {
        AppObservation.pulling(AppObservation.stream(upstream, topic: topic, map: map), topic: topic) { observed in
            switch observed {
            case let .value(value): .value(value)
            case .gap: .gap
            case let .stale(error): .stale(PresentationError.map(error))
            case .current: .current
            }
        }
    }

    func deviceCatalog() async throws -> DesktopDeviceCatalog {
        Self.catalog(try await client.devices())
    }

    private static func catalog(_ list: DeviceList) -> DesktopDeviceCatalog {
        DesktopDeviceCatalog(
            devices: list.devices.map(Self.device),
            diagnostics: list.diagnostics.map { diagnostic in
                DesktopRuntimeDiagnostic(
                    source: .deviceDiscovery,
                    code: diagnostic.code,
                    status: .degraded,
                    subjectID: nil
                )
            }
        )
    }

    func runtimeActivities() async throws -> [DesktopRuntimeActivity] {
        Self.runtimeActivities(try await client.sessions().sessions)
    }

    func observeRuntimeActivities() async -> AsyncThrowingStream<DesktopObserved<[DesktopRuntimeActivity]>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<[SessionSnapshot]>.sessions),
            topic: "sessions"
        ) { Self.runtimeActivities($0) }
    }

    func runtimeToolCapabilities(deviceID: String) async throws -> [DesktopRuntimeToolCapability] {
        try await client.toolCapabilities(deviceID: deviceID).capabilities.map { capability in
            DesktopRuntimeToolCapability(
                capabilityID: capability.capabilityID.rawValue,
                status: Self.runtimeStatus(capability.status),
                operations: capability.operations.map { operation in
                    DesktopRuntimeToolOperation(
                        operationID: operation.operationID,
                        status: Self.runtimeStatus(operation.status),
                        diagnosticCode: operation.diagnostic?.code
                    )
                },
                diagnosticCode: capability.diagnostic?.code
            )
        }
    }

    func startDevice(deviceID: String) async throws -> DesktopDevice {
        Self.device(try await client.startDevice(deviceID: deviceID).device)
    }

    func stopDevice(deviceID: String) async throws -> DesktopDevice {
        Self.device(try await client.stopDevice(deviceID: deviceID).device)
    }

    func restartDevice(deviceID: String) async throws -> DesktopDevice {
        Self.device(try await client.restartDevice(deviceID: deviceID).device)
    }

    func takeOverDevice(deviceID: String) async throws {
        _ = try await client.takeOverDevice(deviceID: deviceID)
    }

    func forgetDevice(deviceID: String) async throws {
        _ = try await client.forgetDevice(deviceID: deviceID)
    }

    func deleteDevice(deviceID: String) async throws {
        _ = try await client.deleteDevice(deviceID: deviceID)
    }

    func useDevice(deviceID: String) async throws {
        do {
            _ = try await client.useDevice(deviceID: deviceID)
        } catch let error as TrailClientError
            where error.code == .deviceNotReady
            && error.details.contains(where: { $0.key == "reason" && $0.value == "use_pending" }) {
            // The daemon's deadline passed but it keeps the request and keeps opening: not an
            // error to show. The devices topic moves the card from Opening to In Use (or Failed).
            DesktopLog.runtime.debug("Use still opening device=\(deviceID, privacy: .id)")
        }
    }

    func releaseDevice(deviceID: String) async throws {
        _ = try await client.releaseDevice(deviceID: deviceID)
    }

    func probe(deviceID: String) async throws -> DesktopDeviceProbe {
        Self.deviceProbe(try await client.probeSession(deviceID: deviceID))
    }

    func observeDeviceLock(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceProbeReading>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<SessionProbeResult>>.deviceLock(
                deviceID: deviceID
            )),
            topic: "deviceLock"
        ) { (reading: TrailObservedReading<SessionProbeResult>) -> DesktopDeviceProbeReading in
            switch reading {
            case let .available(probe): .success(Self.deviceProbe(probe))
            case let .unavailable(error): .failure(error)
            }
        }
    }

    private static func deviceProbe(_ probe: SessionProbeResult) -> DesktopDeviceProbe {
        DesktopDeviceProbe(
            sessionID: probe.session.sessionID,
            generation: probe.session.generation,
            readiness: Self.readiness(probe.session.readiness),
            released: probe.released,
            roundTripMilliseconds: probe.roundTripMilliseconds,
            deviceLock: probe.deviceLock.map { DesktopDeviceLock(rawValue: $0.rawValue) ?? .locked }
        )
    }

    /// No host is named: the daemon opens the one the resolved Xcode ships — Device Hub on
    /// Xcode 27, Simulator on Xcode 26.
    func showDevice(deviceID: String) async throws {
        _ = try await client.presentDevice(deviceID: deviceID)
    }

    func observeApplications(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopApplicationInventory, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<ApplicationList>>.applications(deviceID: deviceID)),
            topic: "applications"
        ) { (reading: TrailObservedReading<ApplicationList>) -> Result<DesktopApplicationInventory, any Error> in
            switch reading {
            case let .available(list): .success(Self.applicationInventory(list))
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func applications(deviceID: String) async throws -> DesktopApplicationInventory {
        Self.applicationInventory(try await client.listApplications(deviceID: deviceID))
    }

    nonisolated static func applicationInventory(_ list: ApplicationList) -> DesktopApplicationInventory {
        DesktopApplicationInventory(
            applications: list.applications.map {
                DesktopApplication(
                    id: $0.applicationID,
                    name: $0.name,
                    isSystem: $0.isSystem,
                    bundlePath: $0.bundlePath,
                    version: $0.version,
                    build: $0.build
                )
            },
            selectedApplicationID: list.selectedApplicationID
        )
    }

    func applicationContext(deviceID: String) async throws -> DesktopApplicationContext {
        Self.applicationContext(try await client.applicationContext(deviceID: deviceID))
    }

    func observeApplicationContext(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopApplicationContext>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<ApplicationContextSnapshot>.applicationContext(deviceID: deviceID)),
            topic: "applicationContext"
        ) { Self.applicationContext($0) }
    }

    func applicationIcon(
        deviceID: String,
        applicationID: String,
        revisionHint: String?
    ) async throws -> DesktopApplicationIconLoadResult {
        let result = try await client.applicationIcon(
            deviceID: deviceID,
            applicationID: applicationID,
            revisionHint: revisionHint
        )
        let descriptor = result.descriptor
        guard descriptor.applicationID == applicationID else {
            throw DesktopApplicationIconServiceError.invalidPayload
        }

        switch descriptor.availability {
        case .available:
            guard let revision = descriptor.revision,
                  !revision.isEmpty,
                  descriptor.sha256 == revision,
                  let mediaType = descriptor.mediaType,
                  descriptor.byteCount > 0
            else {
                throw DesktopApplicationIconServiceError.invalidPayload
            }
            if let data = result.data {
                guard data.count == descriptor.byteCount,
                      let icon = DesktopApplicationIcon(
                          data: data,
                          mediaType: mediaType,
                          revision: revision
                      )
                else {
                    throw DesktopApplicationIconServiceError.invalidPayload
                }
                return .available(icon)
            }
            guard revisionHint == revision else {
                throw DesktopApplicationIconServiceError.invalidPayload
            }
            return .unchanged(revision: revision)
        case let .unavailable(reason):
            guard result.data == nil,
                  descriptor.mediaType == nil,
                  descriptor.byteCount == 0,
                  descriptor.sha256 == nil,
                  descriptor.revision == nil
            else {
                throw DesktopApplicationIconServiceError.invalidPayload
            }
            let mapped: DesktopApplicationIconUnavailableReason = switch reason {
            case .applicationNotInstalled: .applicationNotInstalled
            case .iconNotDeclared: .iconNotDeclared
            case .iconAssetMissing: .iconAssetMissing
            case .iconAssetUnreadable: .iconAssetUnreadable
            case .invalidImage: .invalidImage
            case .unsupportedMediaType: .unsupportedMediaType
            case .payloadTooLarge: .payloadTooLarge
            case .providerUnavailable: .providerUnavailable
            }
            return .unavailable(mapped)
        }
    }

    func selectApplication(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt {
        try await receipt(client.selectApplication(deviceID: deviceID, applicationID: applicationID))
    }

    func installApplication(deviceID: String, artifactURL: URL) async throws -> DesktopApplicationReceipt {
        try await receipt(client.installApplication(deviceID: deviceID, bundleURL: artifactURL))
    }

    func uninstallApplication(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt {
        try await receipt(client.uninstallApplication(deviceID: deviceID, applicationID: applicationID))
    }

    func launchApplication(
        deviceID: String,
        applicationID: String?,
        relaunch: Bool,
        arguments: [String]
    ) async throws -> DesktopApplicationReceipt {
        try await receipt(client.launchApplication(
            deviceID: deviceID,
            applicationID: applicationID,
            options: ApplicationLaunchOptions(relaunch: relaunch, arguments: arguments)
        ))
    }

    func activateApplication(deviceID: String, applicationID: String?) async throws -> DesktopApplicationReceipt {
        try await receipt(client.activateApplication(deviceID: deviceID, applicationID: applicationID))
    }

    func terminateApplication(deviceID: String, applicationID: String?) async throws -> DesktopApplicationReceipt {
        try await receipt(client.terminateApplication(deviceID: deviceID, applicationID: applicationID))
    }

    func resetApplication(deviceID: String, applicationID: String?) async throws -> DesktopApplicationReceipt {
        try await receipt(client.resetApplication(deviceID: deviceID, applicationID: applicationID))
    }

    func openURL(deviceID: String, url: URL) async throws -> DesktopApplicationReceipt {
        try await receipt(client.openURL(deviceID: deviceID, url: url))
    }

    func screenInfo(deviceID: String) async throws -> MirrorScreenGeometry {
        try await TrailClientFoldService(client: client).screenInfo(deviceID: deviceID)
    }

    func observeScreenGeometry(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<MirrorScreenGeometry, PresentationError>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<ScreenInfo>>.screenGeometry(deviceID: deviceID)),
            topic: "screenGeometry"
        ) { (reading: TrailObservedReading<ScreenInfo>) -> Result<MirrorScreenGeometry, PresentationError> in
            switch reading {
            case let .available(info):
                return .success(MirrorScreenGeometry(info.geometry))
            case let .unavailable(error):
                DesktopLog.stream.debug("Screen geometry reading unavailable code=\(error: error)")
                return .failure(PresentationError.map(error))
            }
        }
    }

    func resolveDeviceFrame(deviceID: String) async throws -> MirrorDeviceFrame {
        MirrorDeviceFrame(try await client.resolveDeviceFrame(deviceID: deviceID))
    }

    func deviceFold(deviceID: String) async throws -> MirrorDeviceFold {
        try await TrailClientFoldService(client: client).deviceFold(deviceID: deviceID)
    }

    nonisolated func observeDeviceFold(deviceID: String) -> AsyncThrowingStream<MirrorFoldObservation, any Error> {
        TrailClientFoldService(client: client).observeDeviceFold(deviceID: deviceID)
    }

    func changeDevicePose(deviceID: String, pose: FoldPoseName) async throws -> MirrorDeviceFold {
        try await TrailClientFoldService(client: client).changeDevicePose(deviceID: deviceID, pose: pose)
    }

    func deviceModel(deviceID: String) async throws -> URL? {
        try await Self.deviceModel(deviceID: deviceID, client: client)
    }

    /// Models are kept by sha256 under Application Support/TrailDesktop/DeviceModels, as Trail
    /// Mobile keeps them: one download per model the daemon names.
    @MainActor static let deviceModels = DeviceModelLibrary.persistent(appFolder: "TrailDesktop")

    @MainActor
    private static func deviceModel(deviceID: String, client: TrailClient) async throws -> URL {
        try await deviceModels.model(for: deviceID, client: client)
    }

    func captureImage(deviceID: String, applicationID: String?, fullPage: Bool) async throws -> DesktopScreenshot {
        let capture = try await client.startCapture(
            deviceID: deviceID, kind: .image, applicationID: applicationID, fullPage: fullPage
        ).capture
        guard let image = capture.image else {
            throw TrailClientError(code: .internal, message: "The daemon kept no image for the Capture.")
        }
        let png = try Data(contentsOf: capture.url(image.file))
        return DesktopScreenshot(
            png: png,
            geometry: MirrorScreenGeometry(image.geometry),
            sha256: "",
            capture: capture
        )
    }

    func screenshot(deviceID: String) async throws -> DesktopScreenshot {
        let capture = try await client.captureScreenImage(deviceID: deviceID)
        return DesktopScreenshot(
            png: capture.png,
            geometry: MirrorScreenGeometry(capture.geometry),
            sha256: capture.sha256
        )
    }

    func observePerception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<PerceptionSnapshot>>.perception(
                deviceID: deviceID,
                applicationID: applicationID,
                intervalMilliseconds: intervalMilliseconds
            )),
            topic: "perception"
        ) { reading in
            switch reading {
            case let .available(snapshot): .available(Self.perceptionSnapshot(snapshot))
            case let .unavailable(error): .unavailable(PresentationError.map(error))
            }
        }
    }

    static func perceptionSnapshot(_ snapshot: PerceptionSnapshot) -> DesktopPerceptionSnapshot {
        DesktopPerceptionSnapshot(
            id: snapshot.snapshotID,
            applicationID: snapshot.applicationID,
            geometry: MirrorScreenGeometry(snapshot.geometry),
            quality: snapshot.quality.rawValue,
            truncated: snapshot.truncated,
            elements: snapshot.elements.map {
                DesktopPerceptionElement(
                    id: $0.elementID,
                    stableID: $0.stableID,
                    parentID: $0.parentElementID,
                    depth: $0.depth,
                    role: $0.role.rawValue,
                    platformRole: $0.platformRole,
                    accessibilityIdentifier: $0.accessibilityIdentifier,
                    label: $0.label,
                    title: $0.title,
                    value: $0.value,
                    placeholder: $0.placeholder,
                    frame: CGRect(
                        x: $0.frameInScreenPoints.x,
                        y: $0.frameInScreenPoints.y,
                        width: $0.frameInScreenPoints.width,
                        height: $0.frameInScreenPoints.height
                    ),
                    enabled: $0.enabled,
                    focused: $0.focused,
                    selected: $0.selected
                )
            },
            semanticFingerprint: snapshot.semanticFingerprint
        )
    }

    func tap(deviceID: String, point: CGPoint) async throws -> DesktopInputReceipt {
        let normalized = try NormalizedPoint(x: point.x, y: point.y)
        return Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.tap(point: normalized))
        ))
    }

    func swipe(deviceID: String, from: CGPoint, to: CGPoint) async throws -> DesktopInputReceipt {
        let start = try NormalizedPoint(x: from.x, y: from.y)
        let end = try NormalizedPoint(x: to.x, y: to.y)
        let duration = try InputDuration(milliseconds: 250)
        return Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.swipe(from: start, to: end, duration: duration))
        ))
    }

    func type(deviceID: String, text: String) async throws -> DesktopInputReceipt {
        Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.typeFocused(text: text))
        ))
    }

    func pressKey(deviceID: String, key: InputKey) async throws -> DesktopInputReceipt {
        Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.pressKey(key))
        ))
    }

    func home(deviceID: String) async throws -> DesktopInputReceipt {
        Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.home)
        ))
    }

    /// The same Back the mirror's command channel sends: Android's system Back key at once; on
    /// iOS a best-effort edge swipe, which the Runtime only accepts with an observed visual change.
    /// The device ID's namespace (`android-emulator:`) is its platform.
    func back(deviceID: String) async throws -> DesktopInputReceipt {
        if deviceID.hasPrefix("android-emulator:") {
            return Self.input(try await client.performInput(
                deviceID: deviceID,
                action: .physical(.back(bestEffort: false))
            ))
        }
        return Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.back(bestEffort: true)),
            completion: InputCompletionPolicy(mode: .change, signal: .visual)
        ))
    }

    func appSwitcher(deviceID: String) async throws -> DesktopInputReceipt {
        Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.appSwitcher)
        ))
    }

    func shake(deviceID: String) async throws -> DesktopInputReceipt {
        Self.input(try await client.performInput(
            deviceID: deviceID,
            action: .physical(.shake)
        ))
    }

    func openScreenStream(deviceID: String) async throws -> ScreenStream {
        try await client.openScreenStream(deviceID: deviceID)
    }

    func watchScreenStream(deviceID: String) async throws -> ScreenStream {
        try await client.watchScreenStream(deviceID: deviceID)
    }

    func logsCapability(deviceID: String) async throws -> DesktopLogsCapability {
        let report = try await client.toolCapabilities(deviceID: deviceID)
        guard let logs = report.capabilities.first(where: { $0.capabilityID == .logs }) else {
            let missing = DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "logs_capability_missing",
                    message: "The selected provider did not report the Logs capability."
                )
            )
            return DesktopLogsCapability(backfill: missing, follow: missing)
        }
        return DesktopLogsCapability(
            backfill: Self.toolOperation("backfill", in: logs),
            follow: Self.toolOperation("follow", in: logs)
        )
    }

    func logBackfill(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopLogBackfill {
        let result = try await client.readLogBackfill(
            deviceID: deviceID,
            scope: .application,
            applicationID: applicationID
        )
        return DesktopLogBackfill(
            entries: result.entries.map(DesktopLogEntry.init),
            truncated: result.truncated,
            droppedLineCount: result.droppedLineCount,
            diagnosticCodes: result.diagnostics.map(\.code),
            coverageStart: result.coverageStart
        )
    }

    func exportLogArchive(deviceID: String, directory: URL) async throws -> DesktopLogArchiveExport {
        let export = try await client.exportLogArchive(
            deviceID: deviceID,
            destinationDirectory: directory.path
        )
        return DesktopLogArchiveExport(path: export.path, bytes: export.bytes)
    }

    func followLogs(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopLogFollowSubscription {
        let follow = try await client.followLogs(
            deviceID: deviceID,
            scope: .application,
            applicationID: applicationID
        )
        return await Self.makeLogFollowSubscription(
            sessionID: follow.opened.session.sessionID,
            generation: follow.opened.session.generation,
            events: follow.events,
            close: { try await follow.close() }
        )
    }

    static func makeLogFollowSubscription(
        sessionID: String,
        generation: UInt64,
        events upstreamEvents: AsyncThrowingStream<LogFollowEvent, any Error>,
        close upstreamClose: @escaping @Sendable () async throws -> Void
    ) async -> DesktopLogFollowSubscription {
        let pair = AsyncThrowingStream<DesktopLogFollowEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(256)
        )
        let lifecycle = DesktopLogFollowLifecycle(
            sessionID: sessionID,
            continuation: pair.continuation,
            upstreamClose: upstreamClose
        )
        pair.continuation.onTermination = { @Sendable [weak lifecycle] termination in
            guard let lifecycle else { return }
            Task {
                do {
                    try await lifecycle.close()
                } catch {
                    DesktopLog.tools.debug(
                        "Automatic log follow close failed session=\(sessionID, privacy: .id) termination=\(String(describing: termination), privacy: .private) error=\(error: error)"
                    )
                }
            }
        }
        await lifecycle.start {
            await Self.bridgeLogEvents(
                sessionID: sessionID,
                upstreamEvents: upstreamEvents,
                continuation: pair.continuation
            )
        }
        return DesktopLogFollowSubscription(
            sessionID: sessionID,
            generation: generation,
            events: pair.stream,
            close: { try await lifecycle.close() }
        )
    }

    private nonisolated static func bridgeLogEvents(
        sessionID: String,
        upstreamEvents: AsyncThrowingStream<LogFollowEvent, any Error>,
        continuation: AsyncThrowingStream<DesktopLogFollowEvent, any Error>.Continuation
    ) async {
        var sawTerminal = false
        do {
            for try await event in upstreamEvents {
                try Task.checkCancellation()
                let mapped: DesktopLogFollowEvent = switch event {
                case let .entry(sequence, entry):
                    .entry(sequence: sequence, entry: DesktopLogEntry(entry))
                case let .dropped(sequence, count, reason):
                    .dropped(
                        sequence: sequence,
                        count: count,
                        reason: desktopDropReason(reason)
                    )
                case let .closed(sequence, reason):
                    .closed(sequence: sequence, reason: reason)
                }

                switch continuation.yield(mapped) {
                case .enqueued:
                    break
                case .dropped:
                    throw DesktopLogFollowBridgeError.localBufferOverflow
                case .terminated:
                    throw CancellationError()
                @unknown default:
                    throw DesktopLogFollowBridgeError.unknownContinuationState
                }
                if case .closed = mapped {
                    sawTerminal = true
                    continuation.finish()
                    return
                }
            }
            guard sawTerminal else {
                throw DesktopLogFollowBridgeError.endedWithoutTerminalEvent
            }
        } catch is CancellationError {
            DesktopLog.tools.debug(
                "Log follow bridge cancelled session=\(sessionID, privacy: .id)"
            )
            continuation.finish()
        } catch {
            DesktopLog.tools.debug(
                "Log follow bridge failed session=\(sessionID, privacy: .id) error=\(error: error)"
            )
            continuation.finish(throwing: error)
        }
    }

    private nonisolated static func desktopDropReason(
        _ reason: LogFollowDropReason
    ) -> DesktopLogDropReason {
        switch reason {
        case .bufferOverflow: .bufferOverflow
        case .malformedSourceLine: .malformedSourceLine
        case .oversizedSourceLine: .oversizedSourceLine
        }
    }

    private func receipt(_ value: ApplicationOperationReceipt) -> DesktopApplicationReceipt {
        Self.receipt(value)
    }

    static func receipt(_ value: ApplicationOperationReceipt) -> DesktopApplicationReceipt {
        let operation: DesktopApplicationOperation = switch value.operation {
        case .select: .select
        case .install: .install
        case .uninstall: .uninstall
        case .launch: .launch
        case .activate: .activate
        case .terminate: .terminate
        case .reset: .reset
        case .clearData: .clearData
        case .openURL: .openURL
        }
        return DesktopApplicationReceipt(
            operation: operation,
            applicationID: value.applicationID,
            selectedApplicationID: value.selectedApplicationID,
            sequence: value.sequence
        )
    }

    private static func applicationContext(
        _ value: ApplicationContextSnapshot
    ) -> DesktopApplicationContext {
        let presence: DesktopApplicationPresence = switch value.applicationPresence?.presence {
        // On screen without the focus reads as in front: the person sees it either way.
        case .foreground, .visible: .foreground
        case .obscured: .obscured
        case .background: .background
        case .notRunning: .notRunning
        case .unknown, nil: .unknown
        }
        let health: DesktopApplicationContextHealth = switch value.health {
        case .starting: .starting
        case .healthy: .healthy
        case .recovering: .recovering
        case .pullOnly: .pullOnly
        case .stopped: .stopped
        }
        let revision = value.applicationPresence?.revision
            ?? value.observationGeneration.flatMap { generation in
                value.observationSequence.map { sequence in
                    ApplicationContextRevision(generation: generation, sequence: sequence)
                }
            }

        return DesktopApplicationContext(
            deviceID: value.deviceID,
            sessionID: value.sessionID,
            sessionGeneration: value.sessionGeneration,
            selectedApplicationID: value.selectedApplicationID,
            presence: presence,
            observedApplicationID: value.applicationPresence?.observedApplicationID
                ?? value.surfaceApplicationID,
            hint: value.applicationPresence?.hint.map { hint in
                DesktopApplicationPresenceHint(
                    applicationID: hint.applicationID,
                    revision: DesktopApplicationContextRevision(
                        generation: hint.revision.generation,
                        sequence: hint.revision.sequence
                    )
                )
            },
            revision: revision.map {
                DesktopApplicationContextRevision(
                    generation: $0.generation,
                    sequence: $0.sequence
                )
            },
            health: health,
            lastFailureCode: value.lastFailureCode?.rawValue,
            visibleApplicationIDs: value.visibleApplicationIDs ?? value.surfaceApplicationID.map { [$0] } ?? []
        )
    }

    private static func input(_ value: ActionReceipt) -> DesktopInputReceipt {
        DesktopInputReceipt(
            actionID: value.actionID,
            kind: value.kind.rawValue,
            sequence: value.sequence
        )
    }

    private static func toolOperation(
        _ operationID: String,
        in capability: ToolCapabilityAvailability
    ) -> DesktopToolOperationAvailability {
        guard let operation = capability.operations.first(where: { $0.operationID == operationID }) else {
            return DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "logs_\(operationID)_missing",
                    message: "The selected provider did not report the required Logs operation."
                )
            )
        }
        let status: DesktopToolOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        let diagnostic = operation.diagnostic ?? capability.diagnostic
        return DesktopToolOperationAvailability(
            status: status,
            diagnostic: diagnostic.map {
                DesktopToolDiagnostic(code: $0.code, message: $0.message)
            }
        )
    }

    private static func daemon(_ value: RunningDaemon) -> DesktopDaemonIdentity {
        DesktopDaemonIdentity(
            bootID: value.daemonBootID,
            processID: value.processID,
            baseURL: value.baseURL,
            protocolVersion: value.protocolVersion.description
        )
    }

    private static func device(_ value: DeviceDescriptor) -> DesktopDevice {
        let state: DesktopDeviceState = switch value.observedState {
        case .stopped: .stopped
        case .started: .started
        case .transitioning: .transitioning
        case .unavailable: .unavailable
        case .unknown: .unknown
        }
        return DesktopDevice(
            id: value.deviceID,
            reference: value.reference,
            platform: value.platform == .ios ? .iOS : .android,
            name: value.name,
            runtime: value.runtime,
            state: state,
            readiness: readiness(value.sessionReadiness),
            diagnosticCode: value.diagnostic?.code,
            hardwareModel: value.hardwareModel,
            model: value.shownModel,
            manufacturer: value.manufacturer,
            diagnosticMinimumVersion: value.diagnostic?.fields
                .first { $0.key == "minimumMajorVersion" || $0.key == "minimumSdkLevel" }
                .flatMap { Int($0.value) },
            // A disconnected physical device has no connection but is still physical.
            isPhysical: value.environment == .physical,
            transports: value.physicalConnection?.transports.map(DesktopDeviceTransport.init) ?? [],
            activeTransport: value.physicalConnection.map { DesktopDeviceTransport($0.activeTransport) },
            wirelessSetUp: value.physicalConnection?.wirelessSetUp,
            presence: value.presence.map(DesktopDevicePresence.init),
            isKnown: value.isKnown,
            lastSeen: value.lastSeenMilliseconds.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            lastTransport: value.lastTransport.map(DesktopDeviceTransport.init),
            holder: value.holder,
            reportedDisplayState: value.displayState.map(DesktopDeviceDisplayState.init),
            usage: value.usage.map(DesktopDeviceUsage.init)
        )
    }

    private static func readiness(_ value: SessionReadiness) -> DesktopSessionReadiness {
        switch value {
        case .notProbed: .notProbed
        case .probing: .probing
        case .ready: .ready
        case .failed: .failed
        }
    }

    nonisolated static func runtimeActivities(
        _ sessions: [SessionSnapshot]
    ) -> [DesktopRuntimeActivity] {
        sessions.flatMap { session in
            let claimsByOwner = Dictionary(grouping: session.claims, by: \.ownerID)
            let ownerIDs = Set(session.owners.map(\.ownerID))
            let ownerActivities = session.owners.map { owner in
                DesktopRuntimeActivity(
                    id: "owner:\(session.sessionID):\(owner.ownerID)",
                    deviceID: session.deviceID,
                    sessionID: session.sessionID,
                    generation: session.generation,
                    source: .owner,
                    ownerID: owner.ownerID,
                    clientKind: owner.clientKind.rawValue,
                    operation: owner.operation,
                    claimKinds: (claimsByOwner[owner.ownerID] ?? []).map(\.kind).sorted(),
                    acquiredMonotonicNanoseconds: owner.acquiredMonotonicNanoseconds
                )
            }
            let orphanClaimActivities: [DesktopRuntimeActivity] = session.claims.compactMap { claim in
                guard !ownerIDs.contains(claim.ownerID) else { return nil }
                return DesktopRuntimeActivity(
                    id: "claim:\(session.sessionID):\(claim.claimID)",
                    deviceID: session.deviceID,
                    sessionID: session.sessionID,
                    generation: session.generation,
                    source: .claim,
                    ownerID: claim.ownerID,
                    clientKind: nil,
                    operation: claim.kind,
                    claimKinds: [claim.kind],
                    acquiredMonotonicNanoseconds: nil
                )
            }
            return ownerActivities + orphanClaimActivities
        }
        .sorted { lhs, rhs in
            let lhsAcquired = lhs.acquiredMonotonicNanoseconds ?? 0
            let rhsAcquired = rhs.acquiredMonotonicNanoseconds ?? 0
            if lhsAcquired != rhsAcquired { return lhsAcquired > rhsAcquired }
            return lhs.id < rhs.id
        }
    }

    private nonisolated static func runtimeStatus(_ status: AdapterStatus) -> DesktopRuntimeSignalStatus {
        switch status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        case .notConfigured: .notConfigured
        }
    }

    private nonisolated static func platformSetupReason(
        _ reason: HostPlatformSetupReason
    ) -> DesktopPlatformSetupReason {
        switch reason {
        case .xcodeNotInstalled: .xcodeNotInstalled
        case .xcodeUnsupported: .xcodeUnsupported
        case .macOSUnsupported: .macOSUnsupported
        case .androidSDKNotFound: .androidSDKNotFound
        }
    }

    private nonisolated static func runtimeStatus(
        _ status: ToolCapabilityStatus
    ) -> DesktopRuntimeSignalStatus {
        switch status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
    }

    private nonisolated static func hostReadinessStatus(
        _ status: HostReadinessStatus
    ) -> DesktopHostReadinessStatus {
        switch status {
        case .ready: .ready
        case .blocked: .blocked
        case .unavailable: .unavailable
        case .notConfigured: .notConfigured
        }
    }

}

enum DesktopLogFollowBridgeError: Error, Hashable, Sendable {
    case endedWithoutTerminalEvent
    case localBufferOverflow
    case unknownContinuationState
}

private actor DesktopLogFollowLifecycle {
    private let sessionID: String
    private let continuation: AsyncThrowingStream<DesktopLogFollowEvent, any Error>.Continuation
    private let upstreamClose: @Sendable () async throws -> Void
    private var bridgeTask: Task<Void, Never>?
    private var closeTask: Task<Void, any Error>?

    init(
        sessionID: String,
        continuation: AsyncThrowingStream<DesktopLogFollowEvent, any Error>.Continuation,
        upstreamClose: @escaping @Sendable () async throws -> Void
    ) {
        self.sessionID = sessionID
        self.continuation = continuation
        self.upstreamClose = upstreamClose
    }

    func start(operation: @escaping @Sendable () async -> Void) {
        guard bridgeTask == nil, closeTask == nil else { return }
        bridgeTask = Task.detached(priority: .userInitiated, operation: operation)
    }

    func close() async throws {
        if let closeTask {
            try await closeTask.value
            return
        }

        let sessionID = self.sessionID
        let continuation = self.continuation
        let bridgeTask = self.bridgeTask
        let upstreamClose = self.upstreamClose
        let task = Task<Void, any Error> {
            bridgeTask?.cancel()
            continuation.finish()
            do {
                try await upstreamClose()
            } catch {
                DesktopLog.tools.debug(
                    "Log follow upstream close failed session=\(sessionID, privacy: .id) error=\(error: error)"
                )
                await bridgeTask?.value
                throw error
            }
            await bridgeTask?.value
        }
        closeTask = task
        try await task.value
    }
}


private extension DesktopReadinessCheckStatus {
    init(_ status: ReadinessCheckStatus) {
        switch status {
        case .passed: self = .passed
        case .attention: self = .attention
        case .blocked: self = .blocked
        case .unknown: self = .unknown
        }
    }
}
