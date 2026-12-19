import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

struct DaemonWireError: Sendable, Hashable {
    let statusCode: Int
    let envelope: Components.Schemas.ErrorEnvelope
}

enum DaemonWireMapper {
    private static let safeErrorDetailKeys: Set<String> = [
        "actionId",
        // An action batch refused or busy: which step (counted from 1) and tool, and the batch.
        "batchId",
        "step",
        "tool",
        // target_not_actionable: where the element is (normalized) and what covers it.
        "coveringElementId",
        "x",
        "y",
        "applicationId",
        "candidateCount",
        "cause",
        // scroll failures (target_not_found, target_not_actionable, scroll_container_not_found,
        // timeout): swipes spent, the direction of the last one and the scrolled container.
        // Counts, an enum word and a snapshot node id, so nothing new leaks.
        "containerId",
        "direction",
        "swipes",
        // runner_build_failed for a stale development Runner APK: which build input changed after
        // the APK was packaged, relative to the Runner's own project (never a user path).
        "changedInput",
        // input_unsupported for text the iOS keyboard cannot type: which character, and where
        // (in characters). One character of the caller's own request, so nothing new leaks.
        "characterOffset",
        "capability",
        "connectionId",
        "cleanupCode",
        // `application_crashed`: which crash, and its summary, so the CLI and an
        // agent can say why the app died and `trail crash show` it without another call.
        "crashId",
        "crashKind",
        "crashCompleteness",
        "crashPendingReason",
        "crashMessage",
        "crashTopFrame",
        "crashOccurredAt",
        "crashOccurredBeforeRequest",
        "processId",
        "cleanupResource",
        "deviceId",
        // A device pairing or Wi‑Fi connection that fails: the stable `SafeDiagnostic` code
        // (`adb_local_network_denied`, `wireless_route_timeout`…) a client turns into guidance.
        "diagnostic",
        "actualStatus",
        "duplicateNamespace",
        "field",
        "elementId",
        "expectedStatus",
        "existingNamespace",
        // Which program hung. Without it a subprocess timeout reaches the CLI, the MCP
        // and the Desktop as "The operation exceeded its deadline." and names nothing — the
        // reader cannot tell xcodebuild from simctl from codesign. Three Runner failures once
        // left a report that could not say what timed out.
        "executable",
        "generation",
        "holderBuild",
        "holderDataHome",
        "holderExecutable",
        "holderOwnerId",
        "holderProcessId",
        "holderSince",
        "namespace",
        "operation",
        "operationId",
        // A refused screen read (B8): the presence the application context observed and how it
        // knew it. State the caller can read itself with `app context`, so nothing new leaks.
        "presence",
        "presenceOrigin",
        // application_not_foreground: the application observed in front (a bundle or package id).
        "foregroundApplicationId",
        "providerId",
        "requiredFlag",
        "existingProviderId",
        "duplicateProviderId",
        "reason",
        "unsupportedCharacter",
        "remediation",
        "requested",
        "requiredMacOSMajorVersion",
        "requiredXcodeMajorVersion",
        "macOSVersion",
        "xcodeVersion",
        // confirmation_required: the effect asked about, its scope and the English summary of
        // what would happen. Fixed words from the daemon, never device data.
        "effect",
        "scope",
        "summary",
        // Platform setup refusals (confirmation_required, insufficient disk): the plan and the
        // space numbers, so CLI/MCP can say what would download and how much room it needs.
        "steps",
        "downloadBytes",
        "peakDiskBytes",
        "needBytes",
        "freeBytes",
        // license_required: the license ids the plan needs accepted, comma-separated.
        "licenses",
        "state",
        "sessionId",
        "setting",
        "settingHelper",
        "sourceId",
        "sourceKind",
        "snapshotId",
        // system_overlay_present: who draws the surface over the app (a bundle or package id).
        "systemOwner",
        // screen_reader_state_mismatch: what the action expected, what the device has, which reader.
        "expected",
        "actual",
        "reader",
        "stableId",
        "supported",
        "table",
        "value",
        "rawValue",
    ]

    static func protocolVersion(_ source: ProtocolVersion) -> Components.Schemas.ProtocolVersion {
        .init(major: Int(source.major), minor: Int(source.minor))
    }

    static func metadata(
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.ResponseMetadata {
        .init(
            protocolVersion: protocolVersion(selectedVersion),
            correlationId: correlationID,
        )
    }

    static func health(
        _ source: DaemonHealthSnapshot,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.HealthResponse {
        .init(
            status: .ready,
            daemonBootId: source.daemonBootID,
            adapters: source.adapters.map { adapter($0) },
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func hostReadiness(
        _ source: HostReadinessReport,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.HostReadinessResponse {
        .init(
            canUseTrail: source.canUseTrail,
            configurationRequired: source.configurationRequired,
            probes: source.probes.map { probe in
                let platform: Components.Schemas.DevicePlatform = switch probe.platform {
                case .iOS: .ios
                case .android: .android
                }
                let status: Components.Schemas.HostReadinessStatus = switch probe.status {
                case .ready: .ready
                case .blocked: .blocked
                case .unavailable: .unavailable
                case .notConfigured: .notConfigured
                }
                return .init(
                    adapterId: probe.adapterID,
                    platform: platform,
                    status: status,
                    availableDeviceCount: probe.availableDeviceCount,
                    diagnostic: probe.diagnostic.map(diagnostic),
                    setupReason: probe.setupReason.map(hostPlatformSetupReason),
                    toolchain: probe.toolchain.map(hostToolchainEvidence),
                    shellFrameAdvisories: probe.shellFrameAdvisories.isEmpty
                        ? nil
                        : probe.shellFrameAdvisories.map(deviceShellFrameDiagnosis),
                    environment: deviceEnvironment(probe.environment),
                    hostChecks: probe.hostChecks.isEmpty ? nil : probe.hostChecks.map(readinessCheck),
                    physicalDevices: probe.physicalDevices.isEmpty
                        ? nil
                        : probe.physicalDevices.map(physicalDeviceReadiness)
                )
            },
            pollExceptions: source.pollExceptions.map(observationPollException),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    private static func deviceEnvironment(
        _ source: DeviceEnvironment
    ) -> Components.Schemas.DeviceEnvironment {
        switch source {
        case .simulator: .simulator
        case .emulator: .emulator
        case .physical: .physical
        }
    }

    private static func readinessCheck(
        _ source: ReadinessCheck
    ) -> Components.Schemas.ReadinessCheck {
        let status: Components.Schemas.ReadinessCheckStatus = switch source.status {
        case .passed: .passed
        case .attention: .attention
        case .blocked: .blocked
        case .unknown: .unknown
        }
        return .init(
            code: source.code,
            status: status,
            diagnostic: source.diagnostic.map(diagnostic)
        )
    }

    private static func physicalDeviceReadiness(
        _ source: PhysicalDeviceReadiness
    ) -> Components.Schemas.PhysicalDeviceReadiness {
        .init(
            deviceId: source.deviceID.rawValue,
            name: source.name,
            checks: source.checks.map(readinessCheck)
        )
    }

    static func observationPollException(
        _ source: ObservationPollException
    ) -> Components.Schemas.ObservationPollException {
        .init(
            code: source.code,
            topics: source.topics,
            platforms: source.platforms.map { platform -> Components.Schemas.DevicePlatform in
                switch platform {
                case .iOS: .ios
                case .android: .android
                }
            },
            intervalMilliseconds: source.intervalMilliseconds,
            reason: source.reason
        )
    }

    static func deviceShellFrameDiagnosis(
        _ source: DeviceShellFrameDiagnosis
    ) -> Components.Schemas.DeviceShellFrameDiagnosis {
        let state: Components.Schemas.DeviceShellFrameState = switch source.state {
        case .available: .available
        case .frameDisabled: .frameDisabled
        case .skinNotDeclared: .skinNotDeclared
        case .skinPathMissing: .skinPathMissing
        case .noHardwareProfile: .noHardwareProfile
        case .configUnreadable: .configUnreadable
        }
        let reason: Components.Schemas.DeviceShellFrameUnrepairableReason? = source.unrepairableReason.map {
            switch $0 {
            case .skinNotOnThisMac: .skinNotOnThisMac
            case .noHardwareProfile: .noHardwareProfile
            case .configUnreadable: .configUnreadable
            }
        }
        return .init(
            deviceId: source.deviceID.rawValue,
            state: state,
            hardwareModel: source.hardwareModel,
            declaredSkinPath: source.declaredSkinPath,
            repair: source.repair.map {
                .init(configPath: $0.configPath, lines: $0.lines, skinPath: $0.skinPath, artSource: $0.artSource)
            },
            unrepairableReason: reason
        )
    }

    static func deviceShellFrameDiagnosisResponse(
        _ source: DeviceShellFrameDiagnosis,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceShellFrameDiagnosisResponse {
        .init(
            diagnosis: deviceShellFrameDiagnosis(source),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func deviceShellFrameRepairResponse(
        _ source: DeviceShellFrameRepairResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceShellFrameRepairResponse {
        .init(
            diagnosis: deviceShellFrameDiagnosis(source.diagnosis),
            applied: source.applied,
            backupPath: source.backupPath,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    /// `screenReaders`: the reader of each device with a ready Session, only in the
    /// REST list; the observation stream carries no reader.
    static func deviceList(
        _ source: DeviceDiscoverySnapshot,
        screenReaders: [DeviceID: TrailRuntime.ScreenReaderState] = [:],
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
        holders: [DeviceID: DeviceHolder] = [:],
        stopping: Set<DeviceID> = [],
        usage: [DeviceID: DeviceUsageProjection] = [:],
    ) throws -> Components.Schemas.DeviceListResponse {
        let references = try DeviceReferenceCatalog().references(for: source.devices)
        return try .init(
            devices: source.devices.map { descriptor in
                guard let reference = references[descriptor.deviceID] else {
                    throw TrailError(
                        code: .internal,
                        message: "Device reference projection omitted a discovered device.",
                    )
                }
                var wire = device(
                    descriptor,
                    reference: reference,
                    holder: holders[descriptor.deviceID].map(deviceHolderWire)
                )
                wire.screenReader = screenReaders[descriptor.deviceID].map(screenReaderState)
                wire.presence = descriptor.presence.map(devicePresence)
                wire.known = descriptor.isKnown
                wire.lastSeenMilliseconds = descriptor.lastSeenMilliseconds
                wire.lastTransport = descriptor.lastTransport.map(deviceTransport)
                let projection = usage[descriptor.deviceID]
                wire.displayState = deviceDisplayState(
                    DeviceDisplayState.derive(
                        descriptor,
                        heldByAnotherTrail: holders[descriptor.deviceID] != nil,
                        isStopping: stopping.contains(descriptor.deviceID),
                        usage: projection?.usage
                    )
                )
                wire.usage = deviceUsage(
                    projection ?? DeviceUsageProjection(usage: .free, clients: [])
                )
                return wire
            },
            diagnostics: source.diagnostics.map(diagnostic),
            notConfigured: source.notConfigured.map(hostPlatformSetup),
            configurationRequired: source.configurationRequired,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    private static func hostPlatformSetup(
        _ source: HostPlatformSetup,
    ) -> Components.Schemas.HostPlatformSetup {
        .init(
            adapterId: source.adapterID,
            platform: source.platform == .iOS ? .ios : .android,
            reason: hostPlatformSetupReason(source.reason),
        )
    }

    private static func hostPlatformSetupReason(
        _ source: HostPlatformSetupReason,
    ) -> Components.Schemas.HostPlatformSetupReason {
        switch source {
        case .xcodeNotInstalled: .xcodeNotInstalled
        case .xcodeUnsupported: .xcodeUnsupported
        case .macOSUnsupported: .macosUnsupported
        case .androidSDKNotFound: .androidSdkNotFound
        }
    }

    static func deviceStart(
        _ source: DaemonDeviceStartResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceStartResponse {
        .init(
            device: device(source.device, reference: source.reference),
            alreadyStarted: source.alreadyStarted,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func deviceStop(
        _ source: DaemonDeviceStopResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceStopResponse {
        .init(
            device: device(source.device, reference: source.reference),
            alreadyStopped: source.alreadyStopped,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func deviceRestart(
        _ source: DaemonDeviceRestartResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceRestartResponse {
        .init(
            device: device(source.device, reference: source.reference),
            wasStopped: source.wasStopped,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    /// The Trail holding a device, as it is on the wire.
    static func deviceHolderWire(_ source: DeviceHolder) -> Components.Schemas.DeviceHolder {
        .init(
            processId: source.processID,
            dataHome: source.dataHome,
            executable: source.executable,
            buildIdentity: source.buildIdentity,
            sinceMilliseconds: source.sinceMilliseconds
        )
    }

    static func deviceForget(
        deviceID: DeviceID,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceForgetResponse {
        .init(
            deviceId: deviceID.rawValue,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func deviceDelete(
        deviceID: DeviceID,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceDeleteResponse {
        .init(
            deviceId: deviceID.rawValue,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func deviceTakeOver(
        deviceID: DeviceID,
        previousHolder: DeviceHolder?,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceTakeOverResponse {
        .init(
            deviceId: deviceID.rawValue,
            previousHolder: previousHolder.map(deviceHolderWire),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func sessionList(
        _ source: [SessionSnapshot],
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.SessionListResponse {
        .init(
            sessions: source.map(session),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func probe(
        _ source: DaemonSessionProbeResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.SessionProbeResponse {
        .init(
            session: session(source.session),
            released: source.released,
            roundTripMilliseconds: Double(source.ping.roundTripNanoseconds) / 1_000_000,
            deviceLock: source.deviceLock.map(deviceLock),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func deviceLock(_ source: DeviceLockState) -> Components.Schemas.DeviceLockState {
        switch source {
        case .locked: .locked
        case .unlocking: .unlocking
        case .unlocked: .unlocked
        }
    }

    static func devicePresentation(
        _ source: DevicePresentationReceipt,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DevicePresentationResponse {
        .init(
            deviceId: source.deviceID.rawValue,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func toolCapabilities(
        _ source: ToolCapabilityReport,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ToolCapabilitiesResponse {
        try .init(
            providerId: source.providerID,
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            capabilities: source.capabilities.map { capability in
                .init(
                    capabilityId: toolCapabilityID(capability.id),
                    status: toolCapabilityStatus(capability.status),
                    operations: capability.operations.map { operation in
                        .init(
                            operationId: operation.id,
                            status: toolCapabilityStatus(operation.status),
                            diagnostic: operation.diagnostic.map(diagnostic),
                        )
                    },
                    diagnostic: capability.diagnostic.map(diagnostic),
                )
            },
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func applicationList(
        _ source: ApplicationList,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.ApplicationListResponse {
        .init(
            applications: source.applications.map(installedApplication),
            selectedApplicationId: source.selectedApplicationID,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func applicationContext(
        _ source: DaemonApplicationContextResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.ApplicationContextResponse {
        let (surface, surfaceApplicationID) = applicationSurface(source.snapshot.surface)
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            sessionGeneration: exactInt64(
                source.sessionGeneration,
                field: "sessionGeneration"
            ),
            surface: surface,
            surfaceApplicationId: surfaceApplicationID,
            visibleApplicationIds: source.snapshot.visibleApplicationIDs,
            selectedApplicationId: source.snapshot.selectedApplicationID,
            applicationPresence: try source.snapshot.applicationPresence.map {
                try applicationPresence($0)
            },
            observationGeneration: try source.snapshot.generation.map {
                try exactInt64($0, field: "observationGeneration")
            },
            observationSequence: try source.snapshot.sequence.map {
                try exactInt64($0, field: "observationSequence")
            },
            observedAtMonotonicNanoseconds: try source.snapshot.observedAtMonotonicNanoseconds.map {
                try exactInt64($0, field: "observedAtMonotonicNanoseconds")
            },
            health: applicationContextHealth(source.snapshot.health),
            lastFailureCode: source.snapshot.lastFailureCode?.rawValue,
            metrics: try .init(
                eventCount: exactInt64(source.snapshot.metrics.eventCount, field: "eventCount"),
                pullCount: exactInt64(source.snapshot.metrics.pullCount, field: "pullCount"),
                recoveryCount: exactInt64(source.snapshot.metrics.recoveryCount, field: "recoveryCount"),
                ignoredObservationCount: exactInt64(
                    source.snapshot.metrics.ignoredObservationCount,
                    field: "ignoredObservationCount"
                )
            ),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func applicationIcon(
        _ source: DaemonApplicationIconDescriptorResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.ApplicationIconResponse {
        let availability: Components.Schemas.ApplicationIconAvailability
        let unavailableReason: Components.Schemas.ApplicationIconUnavailableReason?
        switch source.descriptor.availability {
        case .available:
            availability = .available
            unavailableReason = nil
        case let .unavailable(reason):
            availability = .unavailable
            unavailableReason = .init(rawValue: reason.rawValue)
        }
        let mediaType = source.descriptor.mediaType.flatMap {
            Components.Schemas.ApplicationIconResponse.MediaTypePayload(rawValue: $0)
        }
        return .init(
            applicationId: source.descriptor.applicationID,
            availability: availability,
            unavailableReason: unavailableReason,
            mediaType: mediaType,
            byteCount: source.descriptor.byteCount,
            sha256: source.descriptor.sha256,
            revision: source.descriptor.revision,
            unchanged: source.unchanged,
            assetAvailable: source.assetAvailable,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func installedApplication(
        _ source: InstalledApplication
    ) -> Components.Schemas.InstalledApplication {
        .init(
            applicationId: source.applicationID,
            name: source.name,
            system: source.isSystem,
            bundlePath: source.bundlePath,
            version: source.version,
            build: source.build
        )
    }

    static func applicationDetails(
        _ source: ApplicationDetails,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.ApplicationDetailsResponse {
        .init(
            application: installedApplication(source.application),
            installedAt: source.installedAt,
            updatedAt: source.updatedAt,
            minimumOsVersion: source.minimumOSVersion,
            targetSdkVersion: source.targetSDKVersion,
            compileSdkVersion: source.compileSDKVersion,
            xcodeVersion: source.xcodeVersion,
            xcodeBuild: source.xcodeBuild,
            buildType: source.buildType.flatMap { .init(rawValue: $0.rawValue) },
            urlSchemes: source.urlSchemes,
            linkDomains: source.linkDomains,
            bundleSizeBytes: source.bundleSizeBytes,
            dataSizeBytes: source.dataSizeBytes,
            dataContainerPath: source.dataContainerPath,
            dataAccess: source.dataAccess.flatMap { .init(rawValue: $0.rawValue) },
            distribution: source.distribution.flatMap { .init(rawValue: $0.rawValue) },
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func savedDeepLinks(
        _ source: TrailRuntime.SavedDeepLinkCollection,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.SavedDeepLinkCollectionResponse {
        .init(
            applicationId: source.applicationID,
            links: source.links.map(savedDeepLink),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func savedDeepLinkDeletion(
        applicationID: String,
        linkID: String,
        deleted: Bool,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.SavedDeepLinkDeletionResponse {
        .init(
            applicationId: applicationID,
            linkId: linkID,
            deleted: deleted,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func applicationOperation(
        _ source: ApplicationOperationReceipt,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ApplicationOperationResponse {
        try .init(
            operation: applicationOperation(source.operation),
            deviceId: source.deviceID.rawValue,
            applicationId: source.applicationID,
            selectedApplicationId: source.selectedApplicationID,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            sequence: exactInt(source.sequence, field: "sequence"),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    private static func applicationOperation(
        _ source: ApplicationOperation,
    ) -> Components.Schemas.ApplicationOperation {
        switch source {
        case .select: .select
        case .install: .install
        case .uninstall: .uninstall
        case .launch: .launch
        case .activate: .activate
        case .terminate: .terminate
        case .reset: .reset
        case .clearData: .clearData
        case .openURL: .openUrl
        }
    }

    private static func toolCapabilityID(
        _ source: TrailTools.ToolCapabilityID,
    ) -> Components.Schemas.ToolCapabilityId {
        switch source {
        case .logs: .logs
        case .performance: .performance
        case .accessibility: .accessibility
        case .location: .location
        case .permissions: .permissions
        case .biometrics: .biometrics
        case .clipboard: .clipboard
        case .appData: .appData
        case .network: .network
        case .camera: .camera
        case .screenReader: .screenReader
        case .regional: .regional
        }
    }

    private static func toolCapabilityStatus(
        _ source: TrailTools.ToolCapabilityStatus,
    ) -> Components.Schemas.ToolCapabilityStatus {
        switch source {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
    }

    static func logBackfillScope(
        _ source: Components.Schemas.LogBackfillScope,
    ) -> TrailTools.LogBackfillScope {
        switch source {
        case .device: .device
        case .application: .application
        }
    }

    static func logBackfill(
        _ source: TrailTools.LogBackfillResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.LogBackfillResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            scope: logBackfillScope(source.request.scope),
            applicationId: source.request.applicationID,
            limit: source.request.limit,
            lookbackSeconds: source.request.lookbackSeconds,
            coverageStart: source.coverageStart,
            source: source.request.source.map(logSource),
            entries: source.entries.map { logEntry($0) },
            truncated: source.truncated,
            droppedLineCount: source.droppedLineCount,
            diagnostics: source.diagnostics.map(diagnostic),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func appDataSources(
        _ source: TrailTools.AppDataSourceListResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AppDataSourcesResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            applicationId: source.applicationID,
            sources: source.sources.map(appDataSource),
            note: source.note,
            truncated: source.truncated,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func networkConfiguration(
        _ source: TrailTools.NetworkProxyConfigurationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.NetworkProxyConfigurationResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            proxy: source.proxy,
            mechanism: source.mechanism,
            caInstalled: source.caInstalled,
            requiresRelaunch: source.requiresRelaunch,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func appDataContent(
        _ source: TrailTools.AppDataContentResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AppDataContentResponse {
        let kind: Components.Schemas.AppDataContentKind
        let groups: [Components.Schemas.AppDataGroup]
        let tables: [Components.Schemas.AppDataTable]
        let note: String?
        let truncated: Bool
        switch source.content {
        case let .keyValue(values, valueNote, valueTruncated):
            kind = .keyValue
            groups = values.map(appDataGroup)
            tables = []
            note = valueNote
            truncated = valueTruncated
        case let .tables(values, valueNote, valueTruncated):
            kind = .tables
            groups = []
            tables = values.map(appDataTable)
            note = valueNote
            truncated = valueTruncated
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            applicationId: source.applicationID,
            sourceId: source.sourceID,
            kind: kind,
            groups: groups,
            tables: tables,
            note: note,
            truncated: truncated,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func appDataTablePage(
        _ source: TrailTools.AppDataTableResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AppDataTableResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            applicationId: source.applicationID,
            sourceId: source.sourceID,
            table: source.table,
            columns: source.page.columns,
            rows: source.page.rows,
            totalRows: source.page.totalRows,
            offset: source.page.offset,
            truncated: source.page.truncated,
            note: source.page.note,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func networkClear(
        _ source: TrailTools.NetworkProxyClearResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.NetworkProxyClearResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            cleared: source.cleared,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    private static func appDataSource(
        _ source: TrailTools.AppDataSource,
    ) -> Components.Schemas.AppDataSource {
        .init(
            kind: Components.Schemas.AppDataSourceKind(rawValue: source.kind.rawValue)!,
            name: source.name,
            sourceId: source.sourceID,
        )
    }

    private static func appDataGroup(
        _ source: TrailTools.AppDataGroup,
    ) -> Components.Schemas.AppDataGroup {
        .init(
            name: source.name,
            entries: source.entries.map {
                .init(key: $0.key, value: $0.value, _type: $0.type, truncated: $0.truncated)
            },
            truncated: source.truncated,
        )
    }

    private static func appDataTable(
        _ source: TrailTools.AppDataTable,
    ) -> Components.Schemas.AppDataTable {
        .init(name: source.name, rowCount: source.rowCount, _internal: source.isInternal)
    }

    static func networkProbe(
        _ source: TrailTools.NetworkProxyProbeResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.NetworkProxyProbeResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            verified: source.verified,
            trafficId: source.trafficID,
            processId: source.processID,
            reason: source.reason,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func networkTrafficState(
        _ source: TrailTools.NetworkTrafficState,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.NetworkTrafficStateResponse {
        let lifecycle: Components.Schemas.NetworkTrafficStateResponse.LifecyclePayload = switch source.lifecycle {
        case .off: .off
        case .starting: .starting
        case .intercepting: .intercepting
        case .reattachRequired: .reattachRequired
        case .stopping: .stopping
        case .failed: .failed
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            lifecycle: lifecycle,
            trafficId: source.trafficID,
            applicationId: source.applicationID,
            sessionId: source.sessionID,
            generation: source.generation.map { try exactInt($0, field: "generation") },
            proxy: source.proxy,
            mechanism: source.mechanism,
            caInstalled: source.caInstalled,
            requiresRelaunch: source.requiresRelaunch,
            verified: source.verified,
            openConnectionCount: source.openConnectionCount,
            reason: source.reason,
            source: source.source.map(networkTrafficSource),
            inspector: source.inspector.map(networkTrafficInspector),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func networkTrafficSource(_ source: TrailTools.NetworkTrafficSource) -> Components.Schemas.NetworkTrafficSource {
        switch source {
        case .proxy: .proxy
        case .javascript: .javascript
        }
    }

    static func networkTrafficInspector(_ inspector: TrailTools.NetworkTrafficInspector) -> Components.Schemas.NetworkTrafficInspector {
        .init(endpoint: inspector.endpoint, targetId: inspector.targetID, reactNativeVersion: inspector.reactNativeVersion)
    }

    static func reactNativeStatus(
        _ status: TrailTools.ReactNativeStatus,
        deviceID: DeviceID,
        applicationID: String,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.ReactNativeStatusResponse {
        let state: Components.Schemas.ReactNativeStatusResponse.StatePayload = switch status.state {
        case .connected: .connected
        case .noMetro: .noMetro
        case .targetNotFound: .targetNotFound
        case .ambiguousTarget: .ambiguousTarget
        case .displaced: .displaced
        }
        return .init(
            deviceId: deviceID.rawValue,
            applicationId: applicationID,
            state: state,
            metro: status.metro?.description,
            target: status.target.map { target in
                .init(
                    id: target.id,
                    deviceName: target.deviceName,
                    capabilities: .init(
                        supportsMultipleDebuggers: target.capabilities.supportsMultipleDebuggers,
                        nativePageReloads: target.capabilities.nativePageReloads
                    ),
                    reactNativeVersion: target.reactNativeVersion
                )
            },
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func networkEventBackfill(
        trafficID: String,
        events: [TrailTools.NetworkEvent],
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.NetworkEventBackfillResponse {
        try .init(
            trafficId: trafficID,
            events: events.map(networkEvent),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func networkConditionState(
        _ source: TrailTools.NetworkConditionState,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.NetworkConditionStateResponse {
        try .init(
            trafficId: source.trafficID,
            condition: networkCondition(source.condition),
            generation: exactInt64(source.generation, field: "networkCondition.generation"),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func networkBodyReference(
        _ source: TrailTools.NetworkBodyReference
    ) -> Components.Schemas.NetworkBodyReference {
        .init(
            sha256: source.sha256,
            byteCount: source.byteCount,
            capturedCount: source.capturedCount,
            mediaType: source.mediaType,
            charset: source.charset,
            contentEncoding: source.contentEncoding,
            filename: source.filename,
            truncated: source.truncated
        )
    }

    private static func networkEvent(
        _ source: TrailTools.NetworkEvent
    ) throws -> Components.Schemas.NetworkEvent {
        try .init(
            kind: networkEventKind(source.kind),
            flowId: source.flowID,
            observedAt: source.observedAt,
            monotonicNanoseconds: source.monotonicNanoseconds.map {
                try exactInt64($0, field: "networkEvent.monotonicNanoseconds")
            },
            method: source.method,
            url: source.url,
            status: source.status,
            statusText: source.statusText,
            headers: source.headers.map {
                Components.Schemas.NetworkHeaders(additionalProperties: $0)
            },
            body: source.body.map(networkBodySummary),
            timing: source.timing.map(networkTiming),
            failureStage: source.failureStage.map(networkFailureStage),
            failureKind: source.failureKind.map(networkFailureKind),
            errorCode: source.errorCode,
            errorMessage: source.errorMessage
        )
    }

    private static func networkEventKind(
        _ source: TrailTools.NetworkEventKind
    ) -> Components.Schemas.NetworkEventKind {
        switch source {
        case .request: .request
        case .response: .response
        case .timing: .timing
        case .error: .error
        }
    }

    private static func networkBodySummary(
        _ source: TrailTools.NetworkBodySummary
    ) -> Components.Schemas.NetworkBodySummary {
        .init(
            byteCount: source.byteCount,
            capturedByteCount: source.capturedByteCount,
            truncated: source.truncated,
            contentType: source.contentType,
            reference: source.reference.map(networkBodyReference)
        )
    }

    private static func networkTiming(
        _ source: TrailTools.NetworkTiming
    ) -> Components.Schemas.NetworkTiming {
        return .init(
            totalMilliseconds: source.totalMilliseconds,
            phases: source.phases.map { phase in
                let kind: Components.Schemas.NetworkTimingPhaseKind = switch phase.kind {
                case .upload: .upload
                case .wait: .wait
                case .download: .download
                }
                return .init(
                    kind: kind,
                    startMilliseconds: phase.startMilliseconds,
                    durationMilliseconds: phase.durationMilliseconds
                )
            }
        )
    }

    private static func networkFailureStage(
        _ source: TrailTools.NetworkFailureStage
    ) -> Components.Schemas.NetworkFailureStage {
        switch source {
        case .request: .request
        case .response: .response
        case .connect: .connect
        case .tls: .tls
        case .proxy: .proxy
        case .unknown: .unknown
        }
    }

    private static func networkFailureKind(
        _ source: TrailTools.NetworkFailureKind
    ) -> Components.Schemas.NetworkFailureKind {
        switch source {
        case .dns: .dns
        case .connection: .connection
        case .tls: .tls
        case .timeout: .timeout
        case .cancelled: .cancelled
        case .proxy: .proxy
        case .unknown: .unknown
        }
    }

    private static func networkCondition(
        _ source: TrailTools.NetworkCondition
    ) -> Components.Schemas.NetworkCondition {
        let profile: Components.Schemas.NetworkConditionProfile = switch source.profile {
        case .unlimited: .unlimited
        case .wifi: .wifi
        case .fourG: ._4g
        case .threeG: ._3g
        case .edge: .edge
        case .offline: .offline
        case .custom: .custom
        }
        return .init(
            profile: profile,
            downKbps: source.downKbps,
            upKbps: source.upKbps,
            latencyMs: source.latencyMilliseconds,
            loss: source.loss,
            offline: source.offline
        )
    }

    private static func logBackfillScope(
        _ source: TrailTools.LogBackfillScope,
    ) -> Components.Schemas.LogBackfillScope {
        switch source {
        case .device: .device
        case .application: .application
        }
    }

    static func logSource(_ source: Components.Schemas.LogSource) -> TrailTools.LogSource {
        switch source {
        case .system: .system
        case .javascript: .javascript
        }
    }

    static func logSource(_ source: TrailTools.LogSource) -> Components.Schemas.LogSource {
        switch source {
        case .system: .system
        case .javascript: .javascript
        }
    }

    static func javaScriptLogDetail(_ source: TrailTools.JavaScriptLogDetail) -> Components.Schemas.JavaScriptLogDetail {
        .init(
            consoleType: source.consoleType,
            isException: source.isException,
            stack: source.stack.map {
                .init(
                    functionName: $0.functionName, url: $0.url, line: $0.line, column: $0.column,
                    _internal: $0.isInternal
                )
            }
        )
    }

    static func logEntry(
        _ source: TrailTools.LogEntry,
    ) -> Components.Schemas.LogEntry {
        .init(
            raw: source.raw,
            sourceTimestamp: source.sourceTimestamp,
            sourceLevel: source.sourceLevel,
            severity: logSeverity(source.severity),
            message: source.message,
            tag: source.tag,
            process: source.process,
            subsystem: source.subsystem,
            category: source.category,
            processId: source.processID,
            threadId: source.threadID,
            source: logSource(source.source),
            javascript: source.javascript.map(javaScriptLogDetail),
        )
    }

    static func performanceSample(
        _ source: TrailTools.PerformanceSample,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.PerformanceSampleResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            capturedAt: source.capturedAt,
            applicationId: source.applicationID,
            selectedProcessId: source.selectedProcessID,
            targetSource: performanceTargetSource(source.targetSource),
            metrics: .init(
                cpuPercent: source.metrics.cpuPercent,
                residentMemoryBytes: source.metrics.residentMemoryBytes.map {
                    try exactInt($0, field: "residentMemoryBytes")
                },
                memory: try source.metrics.memory.map(performanceMemory),
                process: source.metrics.process.map(performanceProcess),
                diskIo: try source.metrics.diskIO.map(performanceDiskIO),
                network: source.metrics.network.map(performanceNetwork),
                frames: source.metrics.frames.map(performanceFrames),
                hang: source.metrics.hang.map(performanceHang)
            ),
            note: source.note,
            noteCode: source.noteCode.flatMap { Components.Schemas.PerformanceNoteCode(rawValue: $0.rawValue) },
            diagnostics: source.diagnostics.isEmpty ? nil : source.diagnostics.map(diagnostic),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func locationMutation(
        _ source: LocationMutationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.LocationMutationResponse {
        let mutation: Components.Schemas.LocationMutation = switch source.mutation {
        case .set: .set
        case .clear: .clear
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            mutation: mutation,
            latitude: source.coordinates?.latitude,
            longitude: source.coordinates?.longitude,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func locationReadback(
        _ source: TrailTools.LocationReadbackResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.LocationReadbackResponse {
        let state: Components.Schemas.LocationAppliedState
        let provenance: Components.Schemas.LocationAppliedProvenance
        let revision: UInt64
        let coordinates: TrailTools.LocationCoordinates?
        let place: TrailTools.LocationPlace?
        switch source.state {
        case let .set(value, appliedProvenance, appliedRevision, appliedPlace):
            state = .set
            provenance = locationAppliedProvenance(appliedProvenance)
            revision = appliedRevision
            coordinates = value
            place = appliedPlace
        case let .cleared(appliedProvenance, appliedRevision):
            state = .cleared
            provenance = locationAppliedProvenance(appliedProvenance)
            revision = appliedRevision
            coordinates = nil
            place = nil
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            state: state,
            provenance: provenance,
            revision: exactInt64(revision, field: "location.revision"),
            latitude: coordinates?.latitude,
            longitude: coordinates?.longitude,
            place: place.map(locationPlaceValue),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    private static func locationAppliedProvenance(
        _ source: TrailTools.LocationAppliedProvenance
    ) -> Components.Schemas.LocationAppliedProvenance {
        switch source {
        case .direct: .direct
        case .trip: .trip
        }
    }

    static func locationPlaces(
        _ source: TrailTools.LocationPlacesSnapshot,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.LocationPlacesResponse {
        .init(
            // The recents order (pinned first, then last use): the list clients show as it is.
            places: source.recents.map(locationPlace),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func locationTrip(
        deviceID: DeviceID,
        status source: TrailTools.LocationTripStatus,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.LocationTripStatusResponse {
        try .init(
            deviceId: deviceID.rawValue,
            phase: locationTripPhase(source.phase),
            currentSegmentIndex: source.currentSegmentIndex,
            currentCoordinates: source.currentCoordinates.map(locationCoordinates),
            elapsedMilliseconds: exactInt64(
                source.elapsedMilliseconds,
                field: "elapsedMilliseconds"
            ),
            distanceMeters: source.distanceMeters,
            pathDistanceMeters: source.pathDistanceMeters,
            remainingMeters: source.remainingMeters,
            remainingSeconds: source.remainingSeconds,
            fractionCompleted: source.fractionCompleted,
            mode: source.mode.map(locationTravelMode),
            effectiveSpeedMetersPerSecond: source.effectiveSpeedMetersPerSecond,
            destination: source.destination.map(locationPlaceValue),
            pathRevision: source.pathRevision.map { try exactInt64($0, field: "pathRevision") },
            failureReason: source.failureReason.map(locationTripFailureReason),
            failureDescription: source.failureDescription,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func locationTripPath(
        deviceID: DeviceID,
        state source: DaemonLocationTripPathState,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.LocationTripPathResponse {
        try .init(
            deviceId: deviceID.rawValue,
            pathRevision: exactInt64(source.pathRevision, field: "pathRevision"),
            points: source.points.map(locationCoordinates),
            destination: source.destination.map(locationPlaceValue),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func locationSearch(
        _ source: [TrailTools.LocationPlace],
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.LocationSearchResponse {
        .init(
            places: source.map(locationPlaceValue),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func hostCameraCatalog(
        _ source: DaemonHostCameraCatalogResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.HostCameraCatalogResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            catalog: .init(
                authorization: hostCameraAuthorization(source.catalog.authorization),
                devices: source.catalog.devices.map { device in
                    .init(
                        id: device.id,
                        name: device.name,
                        kind: hostCameraKind(device.kind),
                        supported: device.supported,
                        selected: device.selected,
                        isDefault: device.isDefault,
                        diagnostics: device.diagnostics.map(diagnostic)
                    )
                },
                diagnostics: source.catalog.diagnostics.map(diagnostic)
            ),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func appPermissions(
        _ source: AppPermissionsResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AppPermissionsResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            bundleId: source.bundleID,
            permissions: source.permissions.map { permission in
                try .init(
                    kind: permissionKind(permission.kind),
                    label: permission.label,
                    status: permissionStatus(permission.status),
                    settableStatuses: permission.settableStatuses.map(permissionStatus),
                    nativeIdentifiers: permission.nativeIdentifiers,
                    impacts: permission.impacts.keys.sorted { $0.rawValue < $1.rawValue }.map {
                        status in
                        try .init(
                            status: permissionStatus(status),
                            impact: permissionImpact(permission.impacts[status]!),
                        )
                    },
                    note: permission.note,
                )
            },
            note: source.note,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func biometricMatchOutcome(
        _ source: Components.Schemas.BiometricMatchOutcome,
    ) throws -> TrailTools.BiometricMatchOutcome {
        guard let value = TrailTools.BiometricMatchOutcome(rawValue: source.rawValue) else {
            throw TrailError(code: .invalidArgument, message: "Unknown biometric outcome.")
        }
        return value
    }

    static func biometricPrompt(
        _ source: BiometricPromptResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.BiometricPromptResponse {
        guard let modality = Components.Schemas.BiometricModality(
            rawValue: source.modality.rawValue,
        ) else {
            throw TrailError(code: .internal, message: "Biometric modality has no wire mapping.")
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            active: source.active,
            modality: modality,
            anchor: source.anchor.map {
                .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            },
            purpose: source.purpose == .enrollment ? .enrollment : nil,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func biometricEnrollment(
        _ source: BiometricEnrollmentResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.BiometricEnrollmentResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            enrolled: source.enrolled,
            sensor: source.sensor.flatMap { Components.Schemas.BiometricModality(rawValue: $0.rawValue) },
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func biometricMatch(
        _ source: BiometricMatchResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.BiometricMatchResponse {
        guard let outcome = Components.Schemas.BiometricMatchOutcome(
            rawValue: source.outcome.rawValue,
        ) else {
            throw TrailError(code: .internal, message: "Biometric outcome has no wire mapping.")
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            outcome: outcome,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func clipboardRead(
        _ source: ClipboardReadResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ClipboardReadResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            text: source.text,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    // MARK: Screen reader

    static func screenReaderStateResponse(
        _ source: ScreenReaderStateResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ScreenReaderStateResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            state: screenReaderState(source.state),
            speechRate: source.speechRate.map(screenReaderSpeechRate),
            captionPanel: source.captionPanel,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func screenReaderSpeechRate(
        _ source: TrailTools.ScreenReaderSpeechRate,
    ) -> Components.Schemas.ScreenReaderSpeechRate {
        let scale: Components.Schemas.ScreenReaderSpeechRateScale = switch source.scale {
        case .percent: .percent
        case .multiplier: .multiplier
        }
        return .init(
            value: source.value,
            scale: scale,
            minimum: source.minimum,
            maximum: source.maximum,
            step: source.step,
            defaultValue: source.defaultValue
        )
    }

    static func screenReaderCommand(
        _ source: Components.Schemas.ScreenReaderCommand,
    ) -> TrailTools.ScreenReaderCommand {
        // Same raw values on both sides of the wire.
        TrailTools.ScreenReaderCommand(rawValue: source.rawValue)!
    }

    static func screenReaderCursorTarget(
        _ source: Components.Schemas.ScreenReaderCursorTarget,
    ) throws -> TrailTools.ScreenReaderCursorTarget {
        switch (source.elementId, source.point) {
        case let (id?, nil): return .element(id: id)
        case let (nil, point?): return .point(try NormalizedPoint(x: point.x, y: point.y))
        default:
            throw TrailError(
                code: .invalidArgument,
                message: "`moveTo` takes exactly one of `elementId` or `point`.",
                details: [.init(key: "field", value: "moveTo")],
            )
        }
    }

    static func screenReaderCommandResponse(
        _ source: ScreenReaderCommandResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ScreenReaderCommandResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            command: source.command.flatMap { Components.Schemas.ScreenReaderCommand(rawValue: $0.rawValue) },
            path: Components.Schemas.ScreenReaderCommandPath(rawValue: source.path.rawValue) ?? .gesture,
            cursor: source.cursor.map(screenReaderCursor),
            utterances: source.utterances.map(screenReaderUtterance),
            effect: source.effect.flatMap { Components.Schemas.ScreenReaderCommandEffect(rawValue: $0.rawValue) },
            elapsedMs: source.elapsedMilliseconds,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func screenReaderReadResponse(
        _ source: DaemonRuntimeService.ScreenReaderReadResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ScreenReaderReadResponse {
        let meta = metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        switch source {
        case let .cursor(result):
            return try .init(
                deviceId: result.deviceID.rawValue,
                sessionId: result.sessionID,
                generation: exactInt(result.generation, field: "generation"),
                read: .cursor,
                cursor: result.cursor.map(screenReaderCursor),
                metadata: meta,
            )
        case let .speech(result):
            return try .init(
                deviceId: result.deviceID.rawValue,
                sessionId: result.sessionID,
                generation: exactInt(result.generation, field: "generation"),
                read: .speech,
                utterances: result.utterances.map(screenReaderUtterance),
                next: Int(clamping: result.next.value),
                metadata: meta,
            )
        case let .announcements(result):
            return try .init(
                deviceId: result.deviceID.rawValue,
                sessionId: result.sessionID,
                generation: exactInt(result.generation, field: "generation"),
                read: .announcements,
                announcements: result.announcements.map(applicationAnnouncement),
                next: Int(clamping: result.next.value),
                metadata: meta,
            )
        }
    }

    static func screenReaderCursor(_ source: ScreenReaderCursor) -> Components.Schemas.ScreenReaderCursor {
        .init(
            elementId: source.elementID,
            frame: source.frame.map { .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height) },
            label: source.label,
            applicationId: source.applicationID,
            rotor: source.rotor
        )
    }

    static func screenReaderUtterance(_ source: ScreenReaderUtterance) -> Components.Schemas.ScreenReaderUtterance {
        .init(
            text: source.text,
            timestamp: source.timestamp,
            mark: Int(clamping: source.mark.value),
            group: source.group,
            interrupted: source.interrupted,
            origin: source.origin.flatMap { Components.Schemas.ScreenReaderUtteranceOrigin(rawValue: $0.rawValue) },
            startedAt: source.startedAt,
            endedAt: source.endedAt,
        )
    }

    static func applicationAnnouncement(
        _ source: ApplicationAnnouncement,
    ) -> Components.Schemas.ApplicationAnnouncement {
        .init(
            text: source.text,
            kind: Components.Schemas.ApplicationAnnouncementKind(rawValue: source.kind.rawValue) ?? .announcement,
            priority: source.priority.flatMap { .init(rawValue: $0.rawValue) },
            applicationId: source.applicationID,
            timestamp: source.timestamp,
            mark: Int(clamping: source.mark.value),
        )
    }

    static func clipboardWrite(
        _ source: ClipboardWriteResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ClipboardWriteResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            byteCount: source.byteCount,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func permissionKind(
        _ source: Components.Schemas.PermissionKind,
    ) throws -> TrailTools.PermissionKind {
        guard let value = TrailTools.PermissionKind(rawValue: source.rawValue) else {
            throw TrailError(code: .invalidArgument, message: "Unknown permission kind.")
        }
        return value
    }

    static func permissionStatus(
        _ source: Components.Schemas.PermissionStatus,
    ) throws -> TrailTools.PermissionStatus {
        guard let value = TrailTools.PermissionStatus(rawValue: source.rawValue) else {
            throw TrailError(code: .invalidArgument, message: "Unknown permission status.")
        }
        return value
    }

    private static func permissionKind(
        _ source: TrailTools.PermissionKind,
    ) throws -> Components.Schemas.PermissionKind {
        guard let value = Components.Schemas.PermissionKind(rawValue: source.rawValue) else {
            throw TrailError(code: .internal, message: "Permission kind has no wire mapping.")
        }
        return value
    }

    private static func permissionStatus(
        _ source: TrailTools.PermissionStatus,
    ) throws -> Components.Schemas.PermissionStatus {
        guard let value = Components.Schemas.PermissionStatus(rawValue: source.rawValue) else {
            throw TrailError(code: .internal, message: "Permission status has no wire mapping.")
        }
        return value
    }

    private static func permissionImpact(
        _ source: TrailTools.PermissionChangeImpact,
    ) throws -> Components.Schemas.PermissionChangeImpact {
        guard let value = Components.Schemas.PermissionChangeImpact(rawValue: source.rawValue) else {
            throw TrailError(code: .internal, message: "Permission impact has no wire mapping.")
        }
        return value
    }

    private static func performanceTargetSource(
        _ source: TrailTools.PerformanceTargetSource,
    ) -> Components.Schemas.PerformanceTargetSource {
        switch source {
        case .explicitProcess: .explicitProcess
        case .application: .application
        case .foreground: .foreground
        case .unresolved: .unresolved
        }
    }

    static func accessibilityTreeOptions(
        _ source: Components.Schemas.AccessibilityTreeRequest,
    ) throws -> TrailTools.AccessibilityTreeOptions {
        let detail: TrailTools.AccessibilityTreeDetail
        if let raw = source.detail?.rawValue {
            guard let parsed = TrailTools.AccessibilityTreeDetail(rawValue: raw) else {
                throw TrailError(code: .invalidArgument, message: "Unknown accessibility tree detail.")
            }
            detail = parsed
        } else {
            detail = .standard
        }
        let layers = Set((source.include ?? []).compactMap {
            TrailTools.AccessibilityTreeLayer(rawValue: $0.rawValue)
        })
        return try TrailTools.AccessibilityTreeOptions(
            detail: detail,
            applicationID: source.applicationId,
            layers: layers
        )
    }

    static func accessibilityTree(
        _ source: TrailTools.AccessibilityTreeResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AccessibilityTreeResponse {
        let document = source.document
        guard let platform = Components.Schemas.AccessibilityPlatform(rawValue: document.platform),
              let detail = Components.Schemas.AccessibilityTreeDetail(rawValue: document.detail.rawValue)
        else {
            throw TrailError(code: .protocolMismatch, message: "Accessibility tree platform or detail is invalid.")
        }
        let truncation: Components.Schemas.AccessibilityTreeTruncation?
        if let reason = document.truncation {
            guard let value = Components.Schemas.AccessibilityTreeTruncation(rawValue: reason) else {
                throw TrailError(code: .protocolMismatch, message: "Accessibility tree truncation is invalid.")
            }
            truncation = value
        } else {
            truncation = nil
        }
        return try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            schemaVersion: document.schemaVersion,
            platform: platform,
            applicationId: document.applicationID,
            detail: detail,
            screen: .init(width: document.screen.width, height: document.screen.height),
            observedTraits: document.observedTraits,
            elementCount: document.elementCount,
            collapsedElements: document.collapsedElements,
            offscreenElements: document.offscreenElements,
            keyboardElements: document.keyboardElements,
            systemElements: document.systemElements,
            layers: document.layers?.compactMap {
                Components.Schemas.AccessibilityTreeLayer(rawValue: $0.rawValue)
            },
            filter: document.filter.map {
                .init(applicationId: $0.applicationID, excludedElements: $0.excludedElements)
            },
            truncation: truncation,
            geometry: document.geometry.map { screenGeometry($0) },
            elements: document.elements.map(accessibilityTreeElement),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    private static func accessibilityTreeElement(
        _ source: TrailTools.AccessibilityTreeElement,
    ) throws -> Components.Schemas.AccessibilityTreeElement {
        guard let role = Components.Schemas.AccessibilityElementRole(rawValue: source.role.rawValue) else {
            throw TrailError(code: .protocolMismatch, message: "Accessibility element role is invalid.")
        }
        return try .init(
            id: source.id,
            role: role,
            label: source.label,
            value: source.value,
            hint: source.hint,
            placeholder: source.placeholder,
            roleDescription: source.roleDescription,
            identifier: source.identifier,
            frame: source.frame.map {
                .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            },
            traits: source.traits.isEmpty ? nil : source.traits,
            readingOrder: source.readingOrder,
            applicationId: source.applicationID,
            coveredBy: source.coveredBy,
            offscreen: source.offscreen.flatMap {
                Components.Schemas.AccessibilityTreeElement.OffscreenPayload(rawValue: $0)
            },
            nativeRole: source.nativeRole,
            children: source.children.isEmpty
                ? nil
                : source.children.map(accessibilityTreeElement),
        )
    }

    static func accessibilityHitTest(
        _ source: TrailTools.AccessibilityHitTestResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AccessibilityHitTestResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            point: normalizedPoint(source.point),
            geometry: screenGeometry(source.geometry),
            node: source.node.map { try accessibilityNode($0) },
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    private static func accessibilityNode(
        _ source: TrailTools.AccessibilityNode,
    ) throws -> Components.Schemas.AccessibilityNode {
        return try .init(
            index: source.index,
            parentIndex: source.parentIndex,
            depth: source.depth,
            role: source.role,
            subrole: source.subrole,
            label: source.label,
            identifier: source.identifier,
            value: source.value,
            help: source.help,
            placeholder: source.placeholder,
            roleDescription: source.roleDescription,
            frameInScreenPoints: source.frameInScreenPoints.map(screenRect),
            activationPointInScreenPoints: source.activationPointInScreenPoints.map(screenPoint),
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            traitsRaw: source.traitsRaw.map { try exactInt($0, field: "traitsRaw") },
            secure: source.secure,
            heading: source.heading,
            checkable: source.checkable,
            checked: source.checked,
        )
    }

    private static func perceptionClippedField(
        _ source: TrailRuntime.PerceptionClippedField,
    ) -> Components.Schemas.PerceptionClippedField {
        switch source {
        case .platformRole: .platformRole
        case .label: .label
        case .title: .title
        case .value: .value
        case .placeholder: .placeholder
        }
    }

    private static func perceptionOffscreenHint(
        _ source: TrailRuntime.PerceptionOffscreenHint,
    ) -> Components.Schemas.PerceptionOffscreenHint {
        let side: Components.Schemas.PerceptionOffscreenHint.SidePayload = switch source.side {
        case .above: .above
        case .below: .below
        case .left: .left
        case .right: .right
        }
        return .init(side: side, count: source.count, labels: source.labels)
    }

    static func accessibilitySettingsReadMode(
        _ source: Components.Schemas.AccessibilitySettingsReadMode,
    ) throws -> TrailTools.AccessibilitySettingsReadMode {
        guard let mode = TrailTools.AccessibilitySettingsReadMode(rawValue: source.rawValue) else {
            throw TrailError(code: .invalidArgument, message: "Unknown accessibility settings mode.")
        }
        return mode
    }

    static func accessibilitySettingKey(
        _ source: Components.Schemas.AccessibilitySettingKey,
    ) throws -> TrailTools.AccessibilitySettingKey {
        guard let key = TrailTools.AccessibilitySettingKey(rawValue: source.rawValue) else {
            throw TrailError(code: .invalidArgument, message: "Unknown accessibility setting key.")
        }
        return key
    }

    static func accessibilitySettingState(
        _ source: Components.Schemas.AccessibilitySettingState,
    ) throws -> TrailTools.AccessibilitySettingState {
        try .init(
            key: accessibilitySettingKey(source.key),
            value: source.value,
            supported: source.supported,
            reason: source.reason,
        )
    }

    static func accessibilitySettings(
        _ source: TrailTools.AccessibilitySettingsResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AccessibilitySettingsResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            mode: accessibilitySettingsReadMode(source.mode),
            catalog: source.catalog.map(accessibilitySettingDescriptor),
            settings: source.settings.map(accessibilitySettingState),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func accessibilitySettingMutation(
        _ source: TrailTools.AccessibilitySettingMutationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AccessibilitySettingMutationResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            previous: accessibilitySettingState(source.previous),
            current: accessibilitySettingState(source.current),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func accessibilityServiceRestart(
        _ source: TrailTools.AccessibilityServiceRestartResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.AccessibilityServiceRestartResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            recovered: source.recovered,
            elapsedMilliseconds: source.elapsedMilliseconds,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    private static func accessibilitySettingDescriptor(
        _ source: TrailTools.AccessibilitySettingDescriptor,
    ) -> Components.Schemas.AccessibilitySettingDescriptor {
        .init(
            key: accessibilitySettingKey(source.key),
            kind: accessibilitySettingKind(source.kind),
            acceptedValues: source.acceptedValues,
            note: source.note,
        )
    }

    private static func accessibilitySettingState(
        _ source: TrailTools.AccessibilitySettingState,
    ) -> Components.Schemas.AccessibilitySettingState {
        .init(
            key: accessibilitySettingKey(source.key),
            value: source.value,
            supported: source.supported,
            reason: source.reason,
        )
    }

    private static func accessibilitySettingsReadMode(
        _ source: TrailTools.AccessibilitySettingsReadMode,
    ) -> Components.Schemas.AccessibilitySettingsReadMode {
        switch source {
        case .fast: .fast
        case .full: .full
        }
    }

    private static func accessibilitySettingKey(
        _ source: TrailTools.AccessibilitySettingKey,
    ) -> Components.Schemas.AccessibilitySettingKey {
        switch source {
        case .appearance: .appearance
        case .textSize: .textSize
        case .displaySize: .displaySize
        case .boldText: .boldText
        case .increaseContrast: .increaseContrast
        case .reduceMotion: .reduceMotion
        case .reduceTransparency: .reduceTransparency
        case .buttonShapes: .buttonShapes
        case .invertColors: .invertColors
        case .colorFilter: .colorFilter
        }
    }

    private static func accessibilitySettingKind(
        _ source: TrailTools.AccessibilitySettingKind,
    ) -> Components.Schemas.AccessibilitySettingKind {
        switch source {
        case .toggle: .toggle
        case .choice: .choice
        }
    }

    private static func logSeverity(
        _ source: TrailTools.LogSeverity,
    ) -> Components.Schemas.LogSeverity {
        switch source {
        case .critical: .critical
        case .error: .error
        case .warning: .warning
        case .notice: .notice
        case .info: .info
        case .debug: .debug
        case .trace: .trace
        case .unknown: .unknown
        }
    }

    static func screenInfo(
        _ source: ScreenInfo,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.ScreenInfoResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            geometry: screenGeometry(source.geometry),
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            capturedAtMonotonicNanoseconds: exactInt(
                source.capturedAtMonotonicNanoseconds,
                field: "capturedAtMonotonicNanoseconds",
            ),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func screenshotHeaders(
        _ source: ScreenCapture,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Operations.CaptureScreenImage.Output.Ok.Headers {
        guard let pixelSize = source.geometry.pixelSize else {
            throw TrailError(
                code: .internal,
                message: "A validated screenshot omitted its pixel dimensions.",
            )
        }
        let viewport = source.geometry.viewportInScreenPoints
        return try .init(
            xTrailProtocolVersion: DaemonWireProtocol.text(for: selectedVersion),
            xTrailCorrelationID: correlationID,
            xTrailDeviceID: source.deviceID.rawValue,
            xTrailSessionID: source.sessionID,
            xTrailSessionGeneration: exactInt(source.generation, field: "generation"),
            xTrailCapturedAtNanoseconds: exactInt(
                source.capturedAtMonotonicNanoseconds,
                field: "capturedAtMonotonicNanoseconds",
            ),
            xTrailViewportX: viewport.x,
            xTrailViewportY: viewport.y,
            xTrailViewportWidth: viewport.width,
            xTrailViewportHeight: viewport.height,
            xTrailPixelWidth: pixelSize.width,
            xTrailPixelHeight: pixelSize.height,
            xTrailScreenScale: source.geometry.scale,
            xTrailScreenOrientation: screenOrientation(source.geometry.orientation),
            xTrailDevicePhysicalOrientation: source.geometry.devicePhysicalOrientation.map {
                devicePhysicalOrientation($0)
            },
            xTrailContentSHA256: source.sha256,
        )
    }

    static func deviceFrame(
        _ source: DaemonDeviceFrameResolution,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.DeviceFrameDescriptor {
        try .init(
            deviceId: source.manifest.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: try source.generation.map { try exactInt($0, field: "generation") },
            resolvedAtMonotonicNanoseconds: exactInt(
                source.resolvedAtMonotonicNanoseconds,
                field: "resolvedAtMonotonicNanoseconds"
            ),
            sourceRevision: source.manifest.sourceRevision,
            revision: source.manifest.revision,
            screenGeometry: screenGeometry(source.manifest.screenGeometry),
            frameSize: .init(
                width: source.manifest.frameSize.width,
                height: source.manifest.frameSize.height
            ),
            displayRect: screenRect(source.manifest.displayRect),
            cornerRadii: .init(
                topLeft: source.manifest.cornerRadii.topLeft,
                topRight: source.manifest.cornerRadii.topRight,
                bottomRight: source.manifest.cornerRadii.bottomRight,
                bottomLeft: source.manifest.cornerRadii.bottomLeft
            ),
            layers: try source.manifest.layers.map(deviceFrameLayer),
            buttons: source.manifest.buttons.map(deviceFrameButton),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func deviceModel(
        _ source: DaemonDeviceModelResolution,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.DeviceModelDescriptor {
        let kind: Components.Schemas.DeviceModelKind = switch source.kind {
        case .foldable3d: .foldable3d
        }
        let format: Components.Schemas.DeviceModelFormat = switch source.format {
        case .usdz: .usdz
        case .androidFoldArt: .androidFoldArt
        }
        return .init(
            deviceId: source.deviceID.rawValue,
            kind: kind,
            format: format,
            sha256: source.sha256,
            byteCount: source.byteCount,
            sourceRevision: source.sourceRevision,
            variants: source.variants,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    static func deviceModelChunkHeaders(
        _ source: DaemonDeviceModelChunk,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Operations.ReadDeviceModelAsset.Output.Ok.Headers {
        let last = source.offset + source.data.count - 1
        return .init(
            xTrailProtocolVersion: DaemonWireProtocol.text(for: selectedVersion),
            xTrailDeviceID: source.deviceID.rawValue,
            xTrailAssetSHA256: source.sha256,
            xTrailAssetByteCount: source.byteCount,
            contentRange: "bytes \(source.offset)-\(last)/\(source.byteCount)",
            contentLength: source.data.count
        )
    }

    static func deviceFrameButton(
        _ source: DaemonDeviceFrameManifest.Button
    ) -> Components.Schemas.DeviceFrameButton {
        func image(_ value: DeviceFrameInlineImage) -> Components.Schemas.DeviceFrameInlineImage {
            .init(
                pixelSize: .init(width: value.pixelSize.width, height: value.pixelSize.height),
                png: value.data.base64EncodedString()
            )
        }
        return .init(
            button: hardwareButton(source.button),
            rect: screenRect(source.rect),
            artwork: source.artwork.map {
                .init(
                    restRect: screenRect($0.restRect),
                    revealedRect: screenRect($0.revealedRect),
                    image: image($0.image),
                    pressedImage: $0.pressedImage.map(image),
                    well: $0.well.map { .init(rect: screenRect($0.rect), image: image($0.image)) }
                )
            }
        )
    }

    static func deviceFrameAssetHeaders(
        _ source: DaemonDeviceFrameAsset,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Operations.ReadDeviceFrameAsset.Output.Ok.Headers {
        guard let contentType = Operations.ReadDeviceFrameAsset.Output.Ok.Headers
            .XTrailAssetContentTypePayload(rawValue: source.contentType)
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The cached device frame asset has an unsupported content type."
            )
        }
        return .init(
            xTrailProtocolVersion: DaemonWireProtocol.text(for: selectedVersion),
            xTrailDeviceID: source.deviceID.rawValue,
            xTrailFrameRevision: source.revision,
            xTrailAssetSHA256: source.sha256,
            xTrailAssetContentType: contentType,
            contentLength: source.data.count
        )
    }

    private static func deviceFrameLayer(
        _ source: DaemonDeviceFrameManifest.Layer
    ) throws -> Components.Schemas.DeviceFrameLayerDescriptor {
        guard let contentType = Components.Schemas.DeviceFrameLayerDescriptor
            .ContentTypePayload(rawValue: source.contentType)
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Runtime returned an unsupported device frame layer content type."
            )
        }
        let role: Components.Schemas.DeviceFrameLayerRole = switch source.role {
        case .shellUnderlay: .shellUnderlay
        case .shellOverlay: .shellOverlay
        case .displayMask: .displayMask
        }
        let maskPolarity: Components.Schemas.DeviceFrameMaskPolarity? = switch source.maskPolarity {
        case .none: nil
        case .some(.visibleAlpha): .visibleAlpha
        case .some(.occludedAlpha): .occludedAlpha
        }
        return .init(
            role: role,
            maskPolarity: maskPolarity,
            pixelSize: .init(width: source.pixelSize.width, height: source.pixelSize.height),
            sourceRect: screenRect(source.sourceRect),
            destinationRect: screenRect(source.destinationRect),
            contentType: contentType,
            sha256: source.sha256,
            byteCount: source.byteCount
        )
    }

    static func applicationPresence(
        _ source: ApplicationPresence
    ) -> Components.Schemas.ApplicationPresence {
        switch source {
        case .foreground: .foreground
        case .visible: .visible
        case .obscured: .obscured
        case .background: .background
        case .notRunning: .notRunning
        case .unknown: .unknown
        }
    }

    static func perceptionSnapshot(
        _ source: PerceptionSnapshot,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.PerceptionSnapshotResponse {
        try .init(
            snapshotId: source.snapshotID,
            projection: perceptionProjection(source.projection),
            deviceId: source.deviceID.rawValue,
            applicationId: source.applicationID,
            geometry: screenGeometry(source.geometry),
            quality: perceptionQuality(source.quality),
            truncated: source.truncated,
            truncationReason: source.truncationReason,
            omittedElementCount: source.omittedElementCount,
            readiness: Components.Schemas.PerceptionReadiness(rawValue: source.readiness.rawValue),
            keyboardVisible: source.keyboardVisible,
            elements: source.elements.map {
                perceptionElement(
                    $0,
                    agentWireForm: source.projection == .agent,
                )
            },
            offscreen: source.offscreen.map { $0.map(perceptionOffscreenHint) },
            presence: source.presence.map(applicationPresence),
            screenReader: source.screenReader.map(screenReaderState),
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            mutationSequence: exactInt(
                source.mutationSequence,
                field: "mutationSequence",
            ),
            capturedAtMonotonicNanoseconds: exactInt(
                source.capturedAtMonotonicNanoseconds,
                field: "capturedAtMonotonicNanoseconds",
            ),
            semanticFingerprint: source.semanticFingerprint,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func inputActionRequest(
        _ source: Components.Schemas.InputActionRequest,
    ) throws -> TrailRuntime.InputActionRequest {
        try .init(
            actionID: source.actionId,
            action: inputAction(source.action),
            completion: inputCompletionPolicy(source.completion),
            scrollIntoView: source.scrollIntoView ?? false,
            expectScreenReader: source.expectScreenReader.map(screenReaderExpectation),
        )
    }

    static func screenReaderExpectation(
        _ source: Components.Schemas.ScreenReaderExpectation,
    ) -> TrailRuntime.ScreenReaderExpectation {
        switch source {
        case .on: .on
        case .off: .off
        }
    }

    static func screenReaderState(
        _ source: TrailRuntime.ScreenReaderState,
    ) -> Components.Schemas.ScreenReaderState {
        let reader: Components.Schemas.ScreenReaderKind = switch source.reader {
        case .voiceOver: .voiceOver
        case .talkBack: .talkBack
        }
        func variant(_ source: TrailRuntime.ScreenReaderVariant) -> Components.Schemas.ScreenReaderVariant {
            switch source {
            case .google: .google
            case .samsung: .samsung
            }
        }
        return .init(
            enabled: source.enabled,
            reader: reader,
            variant: source.variant.map(variant),
            installedVariants: source.installedVariants?.map(variant),
            touchReachesReader: source.touchReachesReader
        )
    }

    static func inputActionResponse(
        _ source: TrailRuntime.ActionReceipt,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
        perceptionProjection: Components.Schemas.PerceptionProjection = .canonical,
    ) throws -> Components.Schemas.InputActionResponse {
        try .init(
            receipt: actionReceipt(
                source,
                correlationID: correlationID,
                protocolVersion: selectedVersion,
                perceptionProjection: perceptionProjection,
            ),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func synchronizationWaitRequest(
        _ source: Components.Schemas.SynchronizationWaitRequest,
    ) throws -> TrailRuntime.SynchronizationWaitRequest {
        try .init(
            applicationID: source.applicationId,
            policy: inputCompletionPolicy(source.policy),
            baseline: source.baseline.map(observationReference),
            visualBaseline: source.visualBaseline.map(visualObservationReference),
            element: source.element.map(elementWaitCondition),
        )
    }

    static func scrollRequest(
        _ source: Components.Schemas.ScrollRequest,
    ) throws -> TrailRuntime.ScrollRequest {
        let direction: TrailRuntime.ScrollDirection = source.direction.map { scrollDirection($0) } ?? .auto
        return try .init(
            applicationID: source.applicationId,
            until: source.until.map(elementWaitCondition),
            direction: direction,
            within: source.within.map { try elementQuery($0) },
            maxSwipes: source.maxSwipes ?? TrailRuntime.ScrollRequest.defaultMaxSwipes,
            timeoutMilliseconds: source.timeoutMs.map { UInt64($0) }
                ?? TrailRuntime.ScrollRequest.defaultTimeoutMilliseconds,
            expectScreenReader: source.expectScreenReader.map(screenReaderExpectation),
        )
    }

    static func scrollResponse(
        _ source: TrailRuntime.ScrollResult,
        deviceID: DeviceID,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
        perceptionProjection: Components.Schemas.PerceptionProjection = .canonical,
    ) throws -> Components.Schemas.ScrollResponse {
        let terminalSnapshot = source.terminalSnapshot.map { snapshot in
            perceptionProjection == .agent
                ? AgentPerceptionProjector().project(snapshot)
                : snapshot
        }
        return try .init(
            deviceId: deviceID.rawValue,
            applicationId: source.applicationID,
            scroll: scrollOutcome(source.outcome),
            element: source.element.map { elementWaitOutcome($0) },
            terminalSnapshot: terminalSnapshot.map {
                try perceptionSnapshot(
                    $0,
                    correlationID: correlationID,
                    protocolVersion: selectedVersion,
                )
            },
            screenReader: source.screenReader.map(screenReaderState),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    private static func scrollDirection(
        _ source: Components.Schemas.ScrollDirection,
    ) -> TrailRuntime.ScrollDirection {
        switch source {
        case .auto: .auto
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        }
    }

    private static func scrollDirection(
        _ source: TrailRuntime.ScrollDirection,
    ) -> Components.Schemas.ScrollDirection {
        switch source {
        case .auto: .auto
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        }
    }

    private static func scrollOutcome(
        _ source: TrailRuntime.ScrollOutcome,
    ) -> Components.Schemas.ScrollOutcome {
        .init(
            swipes: source.swipes,
            direction: scrollDirection(source.direction),
            containerId: source.containerID,
            reachedEnd: source.reachedEnd,
        )
    }

    private static func elementWaitCondition(
        _ source: Components.Schemas.ElementWaitCondition,
    ) throws -> TrailRuntime.ElementWaitCondition {
        let until: TrailRuntime.ElementWaitUntil = switch source.until {
        case .appears: .appears
        case .disappears: .disappears
        case .actionable: .actionable
        case .hasText: .hasText
        }
        return try .init(query: elementQuery(source.query), until: until, text: source.text)
    }

    static func synchronizationWaitResponse(
        _ source: TrailRuntime.SynchronizationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
        perceptionProjection: Components.Schemas.PerceptionProjection = .canonical,
    ) throws -> Components.Schemas.SynchronizationWaitResponse {
        try .init(
            result: synchronizationResult(
                source,
                correlationID: correlationID,
                protocolVersion: selectedVersion,
                perceptionProjection: perceptionProjection,
            ),
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func networkFlowQueryResponse(
        deviceID: DeviceID,
        trafficID: String,
        operation: Components.Schemas.NetworkFlowQueryOperation,
        flowID: String?,
        limit: Int,
        filter: NetworkFlowFilter = .none,
        retained: (events: [NetworkEvent], droppedCount: Int, active: Bool),
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.NetworkFlowQueryResponse {
        var grouped: [String: [NetworkEvent]] = [:]
        var lastIndexes: [String: Int] = [:]
        for (index, event) in retained.events.enumerated() {
            grouped[event.flowID, default: []].append(event)
            lastIndexes[event.flowID] = index
        }
        let orderedIDs = grouped.keys.sorted {
            (lastIndexes[$0] ?? 0) > (lastIndexes[$1] ?? 0)
        }
        let selectedIDs: [String]
        switch operation {
        case .list:
            // Filter the whole ring first: the limit keeps the most recent MATCHES.
            selectedIDs = Array(
                orderedIDs.lazy
                    .filter { filter.isEmpty || filter.matches(events: grouped[$0] ?? []) }
                    .prefix(limit)
            )
        case .detail, .schema:
            guard let flowID, grouped[flowID] != nil else {
                throw TrailError(
                    code: .targetNotFound,
                    message: "The retained Network flow was not found.",
                    details: [.init(key: "flowId", value: flowID ?? "missing")]
                )
            }
            selectedIDs = [flowID]
        }

        let summaries = selectedIDs.compactMap { id in
            grouped[id].map { networkFlowSummary(flowID: id, events: $0) }
        }
        let selectedEvents = flowID.flatMap { grouped[$0] } ?? []
        let events = operation == .detail
            ? try selectedEvents.suffix(4).map(networkFlowEventDetail)
            : []
        let schemas = operation == .schema
            ? networkBodySchemas(events: selectedEvents)
            : []

        return .init(
            deviceId: deviceID.rawValue,
            trafficId: trafficID,
            operation: operation,
            active: retained.active,
            droppedEventCount: retained.droppedCount,
            flows: summaries,
            events: events,
            schemas: schemas,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion
            )
        )
    }

    private static func networkFlowSummary(
        flowID: String,
        events: [NetworkEvent]
    ) -> Components.Schemas.NetworkFlowSummary {
        let request = events.first { $0.kind == .request }
        let response = events.last { $0.kind == .response }
        let kinds = Array(Set(events.map(\.kind))).sorted { $0.rawValue < $1.rawValue }
        return .init(
            flowId: flowID,
            observedAt: events.last?.observedAt ?? events.first?.observedAt ?? "unknown",
            method: request?.method,
            url: request?.url.map(networkURLSummary),
            status: response?.status,
            eventKinds: kinds.map {
                Components.Schemas.NetworkFlowSummary.EventKindsPayloadPayload(rawValue: $0.rawValue)!
            }
        )
    }

    private static func networkFlowEventDetail(
        _ event: NetworkEvent
    ) throws -> Components.Schemas.NetworkFlowEventDetail {
        .init(
            kind: .init(rawValue: event.kind.rawValue)!,
            observedAt: event.observedAt,
            monotonicNanoseconds: try event.monotonicNanoseconds.map {
                try exactInt($0, field: "networkFlow.monotonicNanoseconds")
            },
            method: event.method,
            url: event.url.map(networkURLSummary),
            status: event.status,
            statusText: event.statusText,
            body: event.body.map(networkFlowBodySummary),
            timing: event.timing.map(networkTiming),
            failureStage: event.failureStage.map {
                .init(rawValue: $0.rawValue)!
            },
            failureKind: event.failureKind.map {
                .init(rawValue: $0.rawValue)!
            },
            errorCode: event.errorCode,
            errorMessage: event.errorMessage
        )
    }

    /// Redacted flow-query body summary: sizes and media type only, never the content reference.
    private static func networkFlowBodySummary(
        _ body: TrailTools.NetworkBodySummary
    ) -> Components.Schemas.NetworkBodySummary {
        .init(
            byteCount: body.byteCount,
            capturedByteCount: body.capturedByteCount,
            truncated: body.truncated,
            contentType: body.contentType
        )
    }

    private static func networkBodySchemas(
        events: [NetworkEvent]
    ) -> [Components.Schemas.NetworkBodySchemaSummary] {
        let directions: [Components.Schemas.NetworkBodySchemaSummary.DirectionPayload] = [
            .request, .response,
        ]
        return directions.map { direction in
            let event = events.last { $0.kind.rawValue == direction.rawValue }
            return .init(
                direction: direction,
                contentType: event?.body?.contentType,
                schemaAvailable: false,
                reason: .bodyNotRetained
            )
        }
    }

    private static func networkURLSummary(_ rawValue: String) -> String {
        guard var components = URLComponents(string: rawValue) else {
            return "redacted-invalid-url"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "redacted-invalid-url"
    }

    static func shutdown(
        daemonBootID: String,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> Components.Schemas.ShutdownResponse {
        .init(
            accepted: true,
            daemonBootId: daemonBootID,
            metadata: metadata(
                correlationID: correlationID,
                protocolVersion: selectedVersion,
            ),
        )
    }

    static func session(_ source: SessionSnapshot) -> Components.Schemas.SessionSnapshot {
        .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            daemonBootId: source.daemonBootID,
            generation: Int(clamping: source.generation),
            bootIdentity: source.bootIdentity,
            state: sessionState(source.state),
            readiness: sessionReadiness(source.readiness),
            owners: source.owners.map(owner),
            claims: source.claims.map(claim),
            refcount: source.refcount,
            health: sessionHealth(source.health),
            createdMonotonicNanoseconds: Int(clamping: source.createdMonotonicNanoseconds),
            idleSinceMonotonicNanoseconds: source.idleSinceMonotonicNanoseconds.map {
                Int(clamping: $0)
            },
            lastFailure: source.lastFailure.map(errorCode),
            staleReleaseCount: Int(clamping: source.staleReleaseCount),
        )
    }

    /// The kind a client says it is. `daemon` is the daemon's own and never accepted from a client.
    static func sessionClientKind(
        _ source: Components.Schemas.ClientKind,
    ) throws -> SessionClientKind {
        // Through Trail Remote's listener the daemon names the client itself, whatever it claims.
        if DaemonRemoteRequest.caller != nil { return .remote }
        switch source {
        case .cli: return .cli
        case .desktop: return .desktop
        case .mcp: return .mcp
        case .remote: return .remote
        case .test: return .test
        case .unknown: return .unknown
        case .daemon:
            throw TrailError(
                code: .invalidArgument,
                message: "The daemon client kind is reserved for the daemon's own work.",
                details: [.init(key: "field", value: "clientKind")]
            )
        }
    }

    private static func inputAction(
        _ source: Components.Schemas.InputAction,
    ) throws -> TrailRuntime.InputAction {
        switch source {
        case let .PhysicalTapAction(value):
            if let fingers = value.fingers {
                try .physical(.multiTouch(.tap(point: normalizedPoint(value.point), fingers: fingers)))
            } else {
                try .physical(.tap(point: normalizedPoint(value.point)))
            }
        case let .ElementTapAction(value):
            if let fingers = value.fingers {
                try .element(.multiTouch(
                    application: applicationTarget(value.application),
                    query: elementQuery(value.query),
                    gesture: .tap(fingers: fingers),
                ))
            } else {
                try .element(.tap(
                    application: applicationTarget(value.application),
                    query: elementQuery(value.query),
                ))
            }
        case let .PhysicalDoubleTapAction(value):
            try .physical(.doubleTap(point: normalizedPoint(value.point)))
        case let .ElementDoubleTapAction(value):
            try .element(.doubleTap(
                application: applicationTarget(value.application),
                query: elementQuery(value.query),
            ))
        case let .PhysicalLongPressAction(value):
            try .physical(.longPress(
                point: normalizedPoint(value.point),
                duration: inputDuration(value.durationMilliseconds),
            ))
        case let .ElementLongPressAction(value):
            try .element(.longPress(
                application: applicationTarget(value.application),
                query: elementQuery(value.query),
                duration: inputDuration(value.durationMilliseconds),
            ))
        case let .PhysicalSwipeAction(value):
            if let fingers = value.fingers {
                try .physical(.multiTouch(.swipe(
                    from: normalizedPoint(value.from),
                    to: normalizedPoint(value.to),
                    fingers: fingers,
                    duration: inputDuration(value.durationMilliseconds),
                )))
            } else {
                try .physical(.swipe(
                    from: normalizedPoint(value.from),
                    to: normalizedPoint(value.to),
                    duration: inputDuration(value.durationMilliseconds),
                ))
            }
        case let .PhysicalDragAction(value):
            try .physical(.drag(
                from: normalizedPoint(value.from),
                to: normalizedPoint(value.to),
                holdDuration: inputDuration(value.holdDurationMilliseconds),
                moveDuration: inputDuration(value.durationMilliseconds),
            ))
        case let .PhysicalTypeAction(value):
            .physical(.typeFocused(text: value.text))
        case let .ElementTypeAction(value):
            try .element(.type(
                application: applicationTarget(value.application),
                query: elementQuery(value.query),
                text: value.text,
            ))
        case let .ElementFillAction(value):
            try .element(.fill(
                application: applicationTarget(value.application),
                query: elementQuery(value.query),
                text: value.text,
            ))
        case let .PhysicalPressKeyAction(value):
            .physical(.pressKey(
                inputKey(value.key),
                modifiers: Set((value.modifiers ?? []).map(inputKeyModifier))
            ))
        case .PhysicalHomeAction:
            .physical(.home)
        case let .PhysicalBackAction(value):
            .physical(.back(bestEffort: value.bestEffort))
        case .PhysicalAppSwitcherAction:
            .physical(.appSwitcher)
        case .PhysicalShakeAction:
            .physical(.shake)
        case let .PhysicalPressButtonAction(value):
            try .physical(.pressButton(
                hardwareButton(value.button),
                hold: inputDuration(value.holdMilliseconds),
            ))
        case let .PhysicalPinchAction(value):
            try .physical(.multiTouch(.pinch(
                center: normalizedPoint(value.center),
                scale: value.scale ?? 1,
                degrees: value.degrees ?? 0,
                fingers: value.fingers ?? 2,
                duration: inputDuration(value.durationMilliseconds),
            )))
        case let .ElementPinchAction(value):
            try .element(.multiTouch(
                application: applicationTarget(value.application),
                query: elementQuery(value.query),
                gesture: .pinch(
                    scale: value.scale ?? 1,
                    degrees: value.degrees ?? 0,
                    fingers: value.fingers ?? 2,
                    duration: inputDuration(value.durationMilliseconds),
                ),
            ))
        case let .PhysicalMultiTouchAction(value):
            try .physical(.multiTouch(.paths(
                from: value.from.map(normalizedPoint),
                to: value.to.map(normalizedPoint),
                duration: inputDuration(value.durationMilliseconds),
            )))
        }
    }

    static func hardwareButton(
        _ source: Components.Schemas.HardwareButton,
    ) -> TrailRuntime.HardwareButton {
        switch source {
        case .volumeUp: .volumeUp
        case .volumeDown: .volumeDown
        case .power: .power
        case .action: .action
        case .cameraControl: .cameraControl
        }
    }

    static func hardwareButton(
        _ source: TrailRuntime.HardwareButton,
    ) -> Components.Schemas.HardwareButton {
        switch source {
        case .volumeUp: .volumeUp
        case .volumeDown: .volumeDown
        case .power: .power
        case .action: .action
        case .cameraControl: .cameraControl
        }
    }

    private static func normalizedPoint(
        _ source: Components.Schemas.NormalizedPoint,
    ) throws -> TrailRuntime.NormalizedPoint {
        try .init(x: source.x, y: source.y)
    }

    private static func inputDuration(_ milliseconds: Int) throws -> TrailRuntime.InputDuration {
        guard let value = UInt64(exactly: milliseconds) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Input duration must be zero or greater.",
                details: [.init(key: "field", value: "duration")],
            )
        }
        return try .init(milliseconds: value)
    }

    private static func applicationTarget(
        _ source: Components.Schemas.ApplicationTarget,
    ) throws -> TrailRuntime.ApplicationTarget {
        switch source.kind {
        case .foreground:
            guard source.identifier == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Foreground application target cannot include an identifier.",
                )
            }
            return .foreground
        case .identifier:
            guard let identifier = source.identifier else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Identifier application target requires an identifier.",
                )
            }
            return try .init(identifier: identifier)
        }
    }

    private static func elementQuery(
        _ source: Components.Schemas.ElementQuery,
    ) throws -> TrailRuntime.ElementQuery {
        var resolved: AgentScreenReferences.Reference?
        if let reference = source.elementId {
            // `e23` names an element of the last screen shown for the device. It becomes that
            // element's identity here, and the Runtime finds it again in a fresh read.
            guard let reader = AgentScreenReferences.reader,
                  let identity = AgentScreenReferences.shared.resolve(reference, for: reader)
            else {
                throw TrailRuntime.TrailError(
                    code: .targetNotFound,
                    message: "No screen was shown with that reference for this device. Read the snapshot, "
                        + "then use the references it prints (for example e23).",
                    details: [.init(key: "reason", value: "stale_ref")]
                )
            }
            resolved = identity
        }
        return try .init(
            value: source.value,
            label: source.label,
            accessibilityIdentifier: source.accessibilityIdentifier,
            role: source.role.map(runtimePerceptionRole),
            index: source.index,
            stableID: resolved?.stableID,
            elementReference: source.elementId,
            referenceScreen: resolved?.screen,
        )
    }

    static func wireError(
        _ error: any Error,
        correlationID: String,
    ) -> DaemonWireError {
        let normalized: TrailRuntime.TrailError = if let trailError = error as? TrailRuntime.TrailError {
            trailError
        } else if error is CancellationError {
            TrailRuntime.TrailError(
                code: .cancelled,
                message: "The daemon operation was cancelled.",
            )
        } else {
            TrailRuntime.TrailError(
                code: .internal,
                message: "The daemon could not complete the operation.",
                causes: [.internal],
            )
        }
        return wireError(normalized, correlationID: correlationID)
    }

    static func wireError(
        _ error: TrailRuntime.TrailError,
        correlationID: String,
    ) -> DaemonWireError {
        let model = errorModel(error, correlationID: correlationID)
        return DaemonWireError(
            statusCode: statusCode(for: error.code),
            envelope: .init(ok: false, error: model),
        )
    }

    static func errorModel(
        _ error: TrailRuntime.TrailError,
        correlationID: String,
    ) -> Components.Schemas.TrailError {
        .init(
            code: errorCode(error.code),
            message: error.message,
            retryable: error.retryable,
            correlationId: correlationID,
            details: safeErrorDetails(error),
            causes: error.causes.map(errorCode),
        )
    }

    /// The error's details a client may see: only allowlisted keys leave the daemon.
    static func safeErrorDetails(_ error: TrailRuntime.TrailError) -> [Components.Schemas.ErrorDetail] {
        error.details.compactMap { detail in
            guard safeErrorDetailKeys.contains(detail.key) else { return nil }
            return .init(key: detail.key, value: detail.value)
        }
    }

    static func errorResponse(
        _ error: any Error,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) -> (statusCode: Int, response: Components.Responses.ErrorResponse) {
        let mapped = wireError(error, correlationID: correlationID)
        return (
            mapped.statusCode,
            .init(
                headers: .init(
                    xTrailProtocolVersion: DaemonWireProtocol.text(for: selectedVersion),
                ),
                body: .json(mapped.envelope),
            ),
        )
    }

    static func errorCode(
        _ source: TrailErrorCode,
    ) -> Components.Schemas.ErrorCode {
        switch source {
        case .invalidArgument: .invalidArgument
        case .unauthenticated: .unauthenticated
        case .forbidden: .forbidden
        case .protocolMismatch: .protocolMismatch
        case .daemonUnavailable: .daemonUnavailable
        case .hostTransportUnavailable: .hostTransportUnavailable
        case .deviceNotFound: .deviceNotFound
        case .deviceAmbiguous: .deviceAmbiguous
        case .deviceNotReady: .deviceNotReady
        case .deviceChanged: .deviceChanged
        case .deviceIdentityConflict: .deviceIdentityConflict
        case .capabilityUnavailable: .capabilityUnavailable
        case .applicationNotForeground: .applicationNotForeground
        case .applicationContextChanged: .applicationContextChanged
        case .applicationNotRunning: .applicationNotRunning
        case .applicationNotInstalled: .applicationNotInstalled
        case .applicationCrashed: .applicationCrashed
        case .applicationNotResponding: .applicationNotResponding
        case .targetNotFound: .targetNotFound
        case .targetAmbiguous: .targetAmbiguous
        case .targetNotActionable: .targetNotActionable
        case .scrollContainerNotFound: .scrollContainerNotFound
        case .inputUnsupported: .inputUnsupported
        case .actionOutcomeUnknown: .actionOutcomeUnknown
        case .systemOverlayPresent: .systemOverlayPresent
        case .runnerBuildFailed: .runnerBuildFailed
        case .runnerInstallFailed: .runnerInstallFailed
        case .runnerUnavailable: .runnerUnavailable
        case .runnerIncompatible: .runnerIncompatible
        case .unsupportedCaptureFormat: .unsupportedCaptureFormat
        case .simulatorFeatureDisabled: .simulatorFeatureDisabled
        case .screenReaderStateMismatch: .screenReaderStateMismatch
        case .claimConflict: .claimConflict
        case .deviceControlConflict: .deviceControlConflict
        case .deviceInUse: .deviceInUse
        case .deviceInUseByThisTrail: .deviceInUseByThisTrail
        case .confirmationRequired: .confirmationRequired
        case .licenseRequired: .licenseRequired
        case .sessionStale: .sessionStale
        case .observationStale: .observationStale
        case .cancelled: .cancelled
        case .timeout: .timeout
        case .internal: ._internal
        }
    }

    static func releaseReason(
        _ source: SessionHoldReleaseReason,
    ) -> Components.Schemas.SessionReleasedEvent.ReasonPayload {
        switch source {
        case .clientRequest: .clientRequest
        case .disconnected: .disconnected
        case .cancelled: .cancelled
        case .daemonShutdown: .daemonShutdown
        case .invalidated: .invalidated
        }
    }

    private static func hostToolchainEvidence(
        _ source: HostToolchainEvidence
    ) -> Components.Schemas.HostToolchainEvidence {
        .init(
            selection: source.selection,
            path: source.path,
            version: source.version,
            build: source.build,
            payloadSkew: source.payloadSkew.map {
                .init(installedVersion: $0.installedVersion, repairCommand: $0.repairCommand)
            },
            selectedVersion: source.selectedVersion,
            selectedPath: source.selectedPath
        )
    }

    private static func adapter(
        _ source: DaemonAdapterDescriptor,
    ) -> Components.Schemas.AdapterHealth {
        let status: Components.Schemas.AdapterHealth.StatusPayload = switch source.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        case .notConfigured:
            .notConfigured
        }
        return .init(
            adapterId: source.adapterID,
            status: status,
            diagnostic: source.diagnostic.map(diagnostic),
        )
    }

    private static func screenGeometry(
        _ source: TrailRuntime.ScreenGeometry,
    ) -> Components.Schemas.ScreenGeometry {
        .init(
            viewportInScreenPoints: screenRect(source.viewportInScreenPoints),
            pixelSize: source.pixelSize.map {
                .init(width: $0.width, height: $0.height)
            },
            scale: source.scale,
            orientation: screenOrientation(source.orientation),
            devicePhysicalOrientation: source.devicePhysicalOrientation.map {
                devicePhysicalOrientation($0)
            },
            display: source.display.map(screenDisplay),
            cornerRadii: source.cornerRadii.map {
                .init(
                    topLeft: $0.topLeft,
                    topRight: $0.topRight,
                    bottomRight: $0.bottomRight,
                    bottomLeft: $0.bottomLeft
                )
            }
        )
    }

    private static func screenDisplay(
        _ source: TrailRuntime.ScreenDisplay
    ) -> Components.Schemas.ScreenDisplay {
        .init(
            identifier: source.identifier,
            panelCount: source.panelCount,
            posture: source.posture.map(devicePosture),
            nativePixelSize: .init(
                width: source.nativePixelSize.width,
                height: source.nativePixelSize.height
            ),
            contentRotation: source.contentRotation
        )
    }

    private static func devicePosture(
        _ source: TrailRuntime.DevicePosture
    ) -> Components.Schemas.DevicePosture {
        switch source {
        case .folded: .folded
        case .unfolded: .unfolded
        }
    }

    private static func devicePosture(
        _ source: Components.Schemas.DevicePosture
    ) -> TrailRuntime.DevicePosture {
        switch source {
        case .folded: .folded
        case .unfolded: .unfolded
        }
    }

    private static func deviceFoldState(
        _ source: DeviceFoldState
    ) -> Components.Schemas.DeviceFoldState {
        .init(
            posture: devicePosture(source.posture),
            hingeAngleDegrees: source.hingeAngleDegrees,
            displayIdentifier: source.displayIdentifier,
            panelCount: source.panelCount,
            orientation: source.orientation.map(devicePhysicalOrientation),
            pose: source.pose.map(devicePose),
            supportedPoses: source.supportedPoses.map(devicePose)
        )
    }

    private static func devicePose(_ source: DevicePose) -> Components.Schemas.DevicePose {
        switch source {
        case .closed: .closed
        case .tent: .tent
        case .laptop: .laptop
        case .book: .book
        case .open: .open
        }
    }

    private static func devicePose(_ source: Components.Schemas.DevicePose) -> DevicePose {
        switch source {
        case .closed: .closed
        case .tent: .tent
        case .laptop: .laptop
        case .book: .book
        case .open: .open
        }
    }

    static func deviceFold(
        _ source: DeviceFoldObservation,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.DeviceFoldResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            state: deviceFoldState(source.state),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func deviceRotationLock(
        _ source: DeviceRotationLockObservation,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.DeviceRotationLockResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            state: .init(
                automatic: source.state.automatic,
                changedByTrail: source.state.changedByTrail,
                lockedTurns: source.state.lockedTurns
            ),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func protectedScreen(
        _ source: ProtectedScreenObservation,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.ProtectedScreenResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            protectedScreen: source.protectedScreen.map(protectedScreen),
            captureShowsProtectedScreens: source.captureShowsProtectedScreens,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    static func protectedScreen(_ source: ProtectedScreen) -> Components.Schemas.ProtectedScreen {
        let kind: Components.Schemas.ProtectedScreenKind = switch source.kind {
        case .lockScreen: .lockScreen
        case .credentialConfirmation: .credentialConfirmation
        case .biometricPrompt: .biometricPrompt
        case .application: .application
        }
        return .init(
            kind: kind,
            credential: source.credential.map { credential in
                switch credential {
                case .pin: .pin
                case .password: .password
                case .pattern: .pattern
                case .swipe: .swipe
                }
            },
            packageName: source.packageName,
            keyboardShown: source.keyboardShown ? true : nil
        )
    }

    /// Exactly one of an id and an absolute path.
    static func captureReference(captureID: String?, path: String?) throws -> DaemonCaptureReference {
        switch (captureID, path) {
        case let (captureID?, nil):
            return .id(captureID)
        case let (nil, path?):
            guard path.hasPrefix("/") else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A Capture path must be absolute.",
                    details: [.init(key: "path", value: path)]
                )
            }
            return .path(URL(fileURLWithPath: path, isDirectory: true))
        default:
            throw TrailError(code: .invalidArgument, message: "Give exactly one of captureId and path.")
        }
    }

    static func captureExportOptions(
        _ request: Components.Schemas.CaptureExportRequest
    ) throws -> DaemonCaptureExportOptions {
        var options = DaemonCaptureExportOptions()
        if let framed = request.framed { options.framed = framed }
        if let background = request.background {
            options.background = background == "none" ? nil : try color(background, field: "background")
        }
        if let aspect = request.aspect {
            options.aspect = switch aspect {
            case .square: .square
            case .portrait: .portrait
            case .fourByFive: .fourByFive
            case .landscape: .landscape
            }
        }
        if let touches = request.touches { options.touches = touches }
        if let touchColor = request.touchColor { options.touchColor = try color(touchColor, field: "touchColor") }
        if let codec = request.codec { options.codec = codec == .h264 ? .h264 : .hevc }
        if let captions = request.captions { options.captions = captions }
        if let mode = request.mode {
            options.mode = switch mode {
            case .original: .original
            case .smart: .smart
            case .accelerated: .accelerated
            case .highlights: .highlights
            }
        }
        guard (request.confirmedPauses?.count ?? 0) <= 1024,
              (request.restored?.count ?? 0) <= 1024,
              (request.failures?.count ?? 0) <= 1024 else {
            throw TrailError(code: .invalidArgument, message: "Each list of video intervals or failures can have up to 1024 entries.")
        }
        options.confirmedPauses = try captureRanges(request.confirmedPauses, field: "confirmedPauses")
        options.restored = try captureRanges(request.restored, field: "restored")
        options.failures = try (request.failures ?? []).map { try captureTime($0, field: "failures") }
        options.minimumPause = try request.minimumPauseMilliseconds.map {
            try captureTime($0, field: "minimumPauseMilliseconds", minimum: 1)
        }
        options.context = try request.contextMilliseconds.map {
            try captureTime($0, field: "contextMilliseconds", minimum: 1)
        }
        options.beforeFailure = try request.beforeFailureMilliseconds.map {
            try captureTime($0, field: "beforeFailureMilliseconds", minimum: 1)
        }
        options.compact = request.compact ?? false
        options.sensitivity = request.sensitivity.map {
            switch $0 {
            case .balanced: .balanced
            case .strict: .strict
            }
        }
        return options
    }

    private static func captureRanges(
        _ ranges: [Components.Schemas.CaptureTimeRange]?, field: String
    ) throws -> [Range<UInt64>] {
        try (ranges ?? []).map { range in
            guard range.startMilliseconds < range.endMilliseconds else {
                throw TrailError(code: .invalidArgument, message: "Each interval in \(field) must end after its start.")
            }
            let start = try captureTime(range.startMilliseconds, field: field)
            let end = try captureTime(range.endMilliseconds, field: field)
            return start..<end
        }
    }

    private static func captureTime(_ milliseconds: Int, field: String, minimum: Int = 0) throws -> UInt64 {
        guard (minimum...Int(Int32.max)).contains(milliseconds) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Use a value from \(minimum) to \(Int32.max) milliseconds for \(field)."
            )
        }
        return UInt64(milliseconds) * 1_000_000
    }

    /// `#RRGGBB`.
    private static func color(_ text: String, field: String) throws -> DaemonCaptureExportOptions.Color {
        guard text.count == 7, text.hasPrefix("#"), let value = UInt32(text.dropFirst(), radix: 16) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A color is #RRGGBB.",
                details: [.init(key: field, value: text)]
            )
        }
        return .init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    static func captureExport(_ source: DaemonCaptureExport) throws -> Components.Schemas.CaptureExport {
        try .init(
            captureId: source.captureID,
            kind: source.kind == .video ? .video : .image,
            path: source.file.path,
            width: max(1, source.width),
            height: max(1, source.height),
            byteCount: exactInt(source.byteCount, field: "byteCount"),
            codec: source.codec.map { $0 == .hevc ? .hevc : .h264 },
            durationMilliseconds: source.durationNanoseconds.map { try exactInt($0 / 1_000_000, field: "durationMilliseconds") },
            frames: source.frames.map { try exactInt($0, field: "frames") },
            captions: source.kind == .video ? source.captions : nil,
            edits: source.edits?.map { edit in
                .init(
                    sourceStartMilliseconds: Int(edit.source.lowerBound / 1_000_000),
                    sourceEndMilliseconds: Int(edit.source.upperBound / 1_000_000),
                    outputStartMilliseconds: Int(edit.output.lowerBound / 1_000_000),
                    outputEndMilliseconds: Int(edit.output.upperBound / 1_000_000)
                )
            },
            scenarioSteps: source.scenarioSteps?.map(captureScenarioStep),
            sourceByteCount: source.sourceByteCount.map { try exactInt($0, field: "sourceByteCount") },
            allocatedByteCount: source.allocatedByteCount.map { try exactInt($0, field: "allocatedByteCount") },
            sourceDurationMilliseconds: source.sourceDurationNanoseconds.map {
                try exactInt($0 / 1_000_000, field: "sourceDurationMilliseconds")
            },
            exportId: source.exportID
        )
    }

    private static func captureScenarioStep(_ mapped: VideoScenarioStep.Mapped) -> Components.Schemas.CaptureScenarioStep {
        let step = mapped.step
        let outcome: Components.Schemas.CaptureScenarioOutcome = switch step.outcome {
        case .passed: .passed
        case .failed: .failed
        case .cancelled: .cancelled
        case .incomplete: .incomplete
        }
        return .init(
            runId: step.runID,
            index: step.index,
            tool: step.tool,
            outcome: outcome,
            partial: step.partial,
            effectUncertain: step.effectUncertain,
            sourceStartMilliseconds: Int(mapped.source.lowerBound / 1_000_000),
            sourceEndMilliseconds: Int(mapped.source.upperBound / 1_000_000),
            outputStartMilliseconds: Int(mapped.output.lowerBound / 1_000_000),
            outputEndMilliseconds: Int(mapped.output.upperBound / 1_000_000)
        )
    }

    /// Absent on the wire when nothing was lost.
    private static func captureInterruptions(
        _ source: [DaemonCaptureManifest.Video.Interruption]?
    ) throws -> [Components.Schemas.CaptureInterruption]? {
        guard let source, !source.isEmpty else { return nil }
        return try source.map { interruption in
            let start = try exactInt(interruption.startNanoseconds / 1_000_000, field: "interruptions.startMilliseconds")
            let duration = try interruption.durationNanoseconds.map {
                try exactInt($0 / 1_000_000, field: "interruptions.durationMilliseconds")
            }
            // A package written by a newer Trail may name a code this one does not know.
            let code = TrailErrorCode(rawValue: interruption.code).map { errorCode($0) } ?? ._internal
            return .init(startMilliseconds: start, durationMilliseconds: duration, code: code)
        }
    }

    static func capture(_ source: DaemonCaptureStatus) throws -> Components.Schemas.Capture {
        let manifest = source.manifest
        let phase: Components.Schemas.CapturePhase = switch source.phase {
        case .recording: .recording
        case .ready: .ready
        case .interrupted: .interrupted
        }
        let size = manifest.screen?.pixelSize
        return try .init(
            captureId: manifest.id,
            kind: manifest.kind == .video ? .video : .image,
            name: manifest.displayName,
            title: manifest.title,
            formatVersion: manifest.formatVersion,
            writerVersion: manifest.writer.version,
            deviceId: manifest.device.id,
            deviceName: manifest.device.name,
            deviceOs: manifest.device.os,
            applicationId: manifest.app?.id,
            applicationName: manifest.app?.name,
            applicationVersion: manifest.app?.version,
            phase: phase,
            createdAt: manifest.createdAt,
            path: source.directory.path,
            foldable: manifest.device.foldable,
            hardwareModel: manifest.device.hardwareModel,
            preview: manifest.preview?.file,
            thumbnail: manifest.preview?.thumbnail,
            previewLook: manifest.preview?.look,
            frame: try manifest.frame.map { frame in
                .init(
                    size: try .init(width: frame.size.width, height: frame.size.height),
                    screenRect: screenRect(frame.screenRect),
                    cornerRadii: .init(
                        topLeft: frame.cornerRadii.topLeft,
                        topRight: frame.cornerRadii.topRight,
                        bottomRight: frame.cornerRadii.bottomRight,
                        bottomLeft: frame.cornerRadii.bottomLeft
                    ),
                    contentRotation: frame.contentRotation,
                    layers: frame.layers.map { layer in
                        .init(
                            role: layer.role,
                            maskPolarity: layer.maskPolarity,
                            file: layer.file,
                            source: screenRect(layer.source),
                            destination: screenRect(layer.destination)
                        )
                    }
                )
            },
            image: manifest.image.flatMap { image in
                manifest.screen.map { geometry in
                    .init(
                        file: image.file,
                        width: max(1, size?.width ?? 1),
                        height: max(1, size?.height ?? 1),
                        geometry: screenGeometry(geometry),
                        hingeAngleDegrees: manifest.fold?.hingeAngleDegrees,
                        view: manifest.view.map { view in
                            .init(
                                hingeAngleDegrees: view.hingeAngleDegrees,
                                rotation: view.rotation,
                                foldTurnShare: view.foldTurnShare
                            )
                        }
                    )
                }
            },
            video: manifest.video.map { video in
                try .init(
                    endedAt: video.endedAt,
                    durationMilliseconds: video.durationNanoseconds.map {
                        try exactInt($0 / 1_000_000, field: "durationMilliseconds")
                    },
                    timeline: video.timeline,
                    segments: video.segments.map { segment in
                        try .init(
                            panel: segment.panel,
                            file: segment.file,
                            width: segment.pixelSize.width,
                            height: segment.pixelSize.height,
                            codec: segment.codec,
                            startMilliseconds: exactInt(segment.startNanoseconds / 1_000_000, field: "startMilliseconds"),
                            frames: exactInt(segment.frames, field: "frames"),
                            skippedFrames: exactInt(segment.skippedFrames, field: "skippedFrames"),
                            byteCount: exactInt(segment.byteCount, field: "byteCount")
                        )
                    },
                    sound: captureVideoSound(video.sound),
                    captions: try video.captions.map { captions in
                        try captions.map {
                            try .init(
                                text: $0.text,
                                startMilliseconds: exactInt($0.start / 1_000_000, field: "startMilliseconds"),
                                endMilliseconds: exactInt($0.end / 1_000_000, field: "endMilliseconds"),
                                wholeEndMilliseconds: $0.wholeEnd.map { try exactInt($0 / 1_000_000, field: "wholeEndMilliseconds") }
                            )
                        }
                    },
                    interruptions: captureInterruptions(video.interruptions),
                    idleSections: video.idleSections?.compactMap { interval in
                        guard let duration = video.durationNanoseconds, interval.upperBound <= duration,
                              interval.upperBound / 1_000_000 <= Int32.max,
                              interval.upperBound / 1_000_000 > interval.lowerBound / 1_000_000 else { return nil }
                        return .init(
                            startMilliseconds: Int(interval.lowerBound / 1_000_000),
                            endMilliseconds: Int(interval.upperBound / 1_000_000)
                        )
                    },
                    rotateByHeldOrientation: manifest.rotateByHeldOrientation ? true : nil
                )
            },
            exports: source.exports?.map { receipt in
                guard let phase = Components.Schemas.CaptureExportStatus.PhasePayload(rawValue: receipt.phase.rawValue) else {
                    throw TrailError(code: .internal, message: "Unknown capture export phase.")
                }
                return try .init(
                    exportId: receipt.exportID,
                    phase: phase,
                    startedAt: receipt.startedAt,
                    progress: receipt.progress,
                    result: receipt.result.map(captureExport)
                )
            }
        )
    }

    /// Report every millisecond touched by a gap once, even for separate submillisecond losses.
    static func audioGaps(_ gaps: [ScreenAudioGap]) throws -> [Components.Schemas.CaptureAudioGap] {
        let unit: UInt64 = 1_000_000
        var ranges: [Range<UInt64>] = []
        for gap in gaps.sorted(by: { $0.startNanoseconds < $1.startNanoseconds }) {
            let (end, overflow) = gap.startNanoseconds.addingReportingOverflow(gap.durationNanoseconds)
            guard !overflow, gap.durationNanoseconds > 0 else {
                throw TrailError(code: .internal, message: "Invalid audio gap in the recording.")
            }
            let lower = gap.startNanoseconds / unit
            let upper = (end - 1) / unit + 1
            if let last = ranges.last, lower < last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, upper)
            } else {
                ranges.append(lower..<upper)
            }
        }
        return try ranges.map {
            try .init(
                startMilliseconds: exactInt($0.lowerBound, field: "gap.startMilliseconds"),
                durationMilliseconds: exactInt($0.upperBound - $0.lowerBound, field: "gap.durationMilliseconds")
            )
        }
    }

    private static func captureVideoSound(_ sound: ScreenVideoSound) throws -> Components.Schemas.CaptureVideoSound {
        func state(_ raw: String) throws -> Components.Schemas.CaptureSoundState {
            guard let state = Components.Schemas.CaptureSoundState(rawValue: raw) else {
                throw TrailError(
                    code: .internal,
                    message: "Sound state is not in the contract.",
                    details: [.init(key: "state", value: raw)]
                )
            }
            return state
        }
        switch sound {
        case .recorded(let track):
            return .init(
                state: try state("recorded"),
                track: try .init(
                    file: track.file,
                    startMilliseconds: exactInt(track.startNanoseconds / 1_000_000, field: "sound.startMilliseconds"),
                    codec: track.codec.rawValue,
                    sampleRate: track.sampleRate,
                    channels: track.channels,
                    byteCount: exactInt(track.byteCount, field: "sound.byteCount"),
                    durationMilliseconds: exactInt(
                        track.durationNanoseconds / 1_000_000,
                        field: "sound.durationMilliseconds"
                    ),
                    gaps: track.gaps.map(audioGaps),
                    gapsTruncated: track.gapsTruncated
                )
            )
        case .off:
            return .init(state: try state("off"))
        case .unavailable(let reason):
            guard let wireReason = Components.Schemas.CaptureSoundUnavailableReason(rawValue: reason.rawValue) else {
                throw TrailError(
                    code: .internal,
                    message: "Sound reason is not in the contract.",
                    details: [.init(key: "reason", value: reason.rawValue)]
                )
            }
            return .init(state: try state("unavailable"), reason: wireReason)
        }
    }

    /// An orientation a device can be held in: upright or landscape, never flat or unknown.
    static func heldOrientation(
        _ source: Components.Schemas.DevicePhysicalOrientation
    ) throws -> TrailRuntime.DevicePhysicalOrientation {
        guard let orientation = TrailRuntime.DevicePhysicalOrientation(rawValue: source.rawValue) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Unknown device orientation.",
                details: [.init(key: "orientation", value: source.rawValue)]
            )
        }
        return try orientation.validatedHeld()
    }

    static func deviceOrientationChange(
        _ source: DeviceOrientationChange,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.DeviceOrientationChangeResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.receipt.sessionID,
            generation: exactInt(source.receipt.generation, field: "generation"),
            sequence: exactInt(source.receipt.sequence, field: "sequence"),
            orientation: devicePhysicalOrientation(source.orientation),
            durationMilliseconds: exactInt(source.durationNanoseconds / 1_000_000, field: "durationMilliseconds"),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    /// Exactly one of `posture`, `pose` and `angleDegrees`; `orientation` from
    static func deviceFoldChange(
        _ source: Components.Schemas.DeviceFoldChangeRequest,
    ) throws -> DeviceFoldChangeRequest {
        let target: DeviceFoldTarget
        switch (source.posture, source.pose, source.angleDegrees) {
        case let (posture?, nil, nil):
            target = .posture(devicePosture(posture))
        case let (nil, pose?, nil):
            target = .pose(devicePose(pose))
        case let (nil, nil, angle?):
            target = .angle(angle)
        default:
            throw TrailError(
                code: .invalidArgument,
                message: "A fold change names exactly one of posture, pose or angleDegrees.",
                details: [.init(key: "field", value: "posture|pose|angleDegrees")]
            )
        }
        var orientation: TrailRuntime.DevicePhysicalOrientation?
        if let wire = source.orientation {
            orientation = TrailRuntime.DevicePhysicalOrientation(rawValue: wire.rawValue)
        }
        guard let sweep = source.sweepMilliseconds else {
            return try DeviceFoldChangeRequest(target: target, orientation: orientation)
        }
        guard sweep >= 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The hinge sweep duration must not be negative.",
                details: [.init(key: "field", value: "sweepMilliseconds")]
            )
        }
        return try DeviceFoldChangeRequest(
            target: target,
            orientation: orientation,
            sweepMilliseconds: UInt64(sweep)
        )
    }

    static func deviceFoldChange(
        _ source: DeviceFoldReceipt,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) throws -> Components.Schemas.DeviceFoldChangeResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            sequence: exactInt(source.sequence, field: "sequence"),
            before: deviceFoldState(source.before),
            after: deviceFoldState(source.after),
            durationMilliseconds: exactInt(
                source.durationNanoseconds / 1_000_000,
                field: "durationMilliseconds"
            ),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    private static func screenPoint(
        _ source: TrailRuntime.ScreenPoint,
    ) -> Components.Schemas.ScreenPoint {
        .init(x: source.x, y: source.y)
    }

    private static func screenRect(
        _ source: TrailRuntime.ScreenRect,
    ) -> Components.Schemas.ScreenRect {
        .init(x: source.x, y: source.y, width: source.width, height: source.height)
    }

    private static func screenOrientation(
        _ source: TrailRuntime.ScreenOrientation,
    ) -> Components.Schemas.ScreenOrientation {
        switch source {
        case .portrait: .portrait
        case .landscape: .landscape
        case .unknown: .unknown
        }
    }

    private static func devicePhysicalOrientation(
        _ source: TrailRuntime.DevicePhysicalOrientation,
    ) -> Components.Schemas.DevicePhysicalOrientation {
        switch source {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .faceUp: .faceUp
        case .faceDown: .faceDown
        case .unknown: .unknown
        }
    }

    private static func perceptionProjection(
        _ source: TrailRuntime.PerceptionProjection
    ) -> Components.Schemas.PerceptionProjection {
        switch source {
        case .canonical: .canonical
        case .agent: .agent
        }
    }

    private static func perceptionQuality(
        _ source: TrailRuntime.PerceptionQuality,
    ) -> Components.Schemas.PerceptionQuality {
        switch source {
        case .complete: .complete
        case .truncated: .truncated
        }
    }

    /// The agent projection travels lean: a 16-hex identity and no `index`/`depth`
    /// (flat, renumbered: `elementId` says the position). The budget it was cut to counts
    /// exactly this form (`AgentPerceptionProjector`).
    private static func perceptionElement(
        _ source: TrailRuntime.PerceptionElement,
        agentWireForm: Bool,
    ) -> Components.Schemas.PerceptionElement {
        return .init(
            elementId: source.elementID,
            stableId: agentWireForm
                ? AgentPerceptionProjector.agentStableID(source.stableID)
                : source.stableID,
            parentElementId: source.parentElementID,
            index: agentWireForm ? nil : source.index,
            depth: agentWireForm ? nil : source.depth,
            role: perceptionRole(source.role),
            platformRole: source.platformRole,
            accessibilityIdentifier: source.accessibilityIdentifier,
            label: source.label,
            title: source.title,
            value: source.value,
            placeholder: source.placeholder,
            frameInScreenPoints: screenRect(source.frameInScreenPoints),
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            heading: source.heading,
            checkable: source.checkable,
            checked: source.checked,
            systemOwner: source.systemOwner,
            scrollable: source.scrollable,
            canScrollForward: source.canScrollForward,
            canScrollBackward: source.canScrollBackward,
            clippedFields: source.clippedFields.map { $0.map(perceptionClippedField) },
            offscreen: source.offscreen.flatMap { Components.Schemas.PerceptionElement.OffscreenPayload(rawValue: $0.rawValue) },
            coveredBy: source.coveredBy,
        )
    }

    private static func perceptionRole(
        _ source: TrailRuntime.PerceptionRole,
    ) -> Components.Schemas.PerceptionRole {
        switch source {
        case .application: .application
        case .window: .window
        case .button: .button
        case .text: .text
        case .textField: .textField
        case .secureTextField: .secureTextField
        case .textArea: .textArea
        case .switch: ._switch
        case .slider: .slider
        case .link: .link
        case .image: .image
        case .list: .list
        case .listItem: .listItem
        case .scrollView: .scrollView
        case .navigationBar: .navigationBar
        case .tabBar: .tabBar
        case .tab: .tab
        case .searchField: .searchField
        case .picker: .picker
        case .progressIndicator: .progressIndicator
        case .keyboard: .keyboard
        case .key: .key
        case .menu: .menu
        case .menuItem: .menuItem
        case .other: .other
        }
    }

    private static func runtimePerceptionRole(
        _ source: Components.Schemas.PerceptionRole,
    ) -> TrailRuntime.PerceptionRole {
        switch source {
        case .application: .application
        case .window: .window
        case .button: .button
        case .text: .text
        case .textField: .textField
        case .secureTextField: .secureTextField
        case .textArea: .textArea
        case ._switch: .switch
        case .slider: .slider
        case .link: .link
        case .image: .image
        case .list: .list
        case .listItem: .listItem
        case .scrollView: .scrollView
        case .navigationBar: .navigationBar
        case .tabBar: .tabBar
        case .tab: .tab
        case .searchField: .searchField
        case .picker: .picker
        case .progressIndicator: .progressIndicator
        case .keyboard: .keyboard
        case .key: .key
        case .menu: .menu
        case .menuItem: .menuItem
        case .other: .other
        }
    }

    private static func actionReceipt(
        _ source: TrailRuntime.ActionReceipt,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
        perceptionProjection: Components.Schemas.PerceptionProjection,
    ) throws -> Components.Schemas.ActionReceipt {
        try .init(
            actionId: source.actionID,
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            sequence: exactInt(source.sequence, field: "sequence"),
            kind: inputActionKind(source.kind),
            scope: inputScope(source.scope),
            outcome: .performed,
            action: inputActionSummary(source.action),
            resolution: source.resolution.map {
                inputResolution($0)
            },
            timing: actionTiming(source.timing),
            synchronization: source.synchronization.map {
                try synchronizationResult(
                    $0,
                    correlationID: correlationID,
                    protocolVersion: selectedVersion,
                    perceptionProjection: perceptionProjection,
                )
            },
            typedField: source.typedField.map(typedFieldReading),
            scroll: source.scroll.map(scrollOutcome),
            screenReader: source.screenReader.map(screenReaderState),
        )
    }

    static func typedFieldReading(
        _ source: TrailRuntime.TypedFieldReading,
    ) -> Components.Schemas.TypedFieldReading {
        .init(value: source.value, secure: source.secure, clipped: source.clipped)
    }

    private static func inputActionSummary(
        _ source: TrailRuntime.InputActionSummary,
    ) -> Components.Schemas.InputActionSummary {
        .init(
            kind: inputActionKind(source.kind),
            scope: inputScope(source.scope),
            application: source.application.map(applicationTarget),
            query: source.query.map(elementQuery),
            point: source.point.map(normalizedPoint),
            endPoint: source.endPoint.map(normalizedPoint),
            durationMilliseconds: source.durationMilliseconds.map(Int.init(clamping:)),
            holdDurationMilliseconds: source.holdDurationMilliseconds.map(Int.init(clamping:)),
            key: source.key.map(inputKey),
            button: source.button.map(hardwareButton),
            modifiers: source.modifiers.map { $0.map(inputKeyModifierWire) },
            fingerCount: source.fingerCount,
            textUTF8ByteCount: source.textUTF8ByteCount,
        )
    }

    private static func inputResolution(
        _ source: TrailRuntime.InputResolution,
    ) -> Components.Schemas.InputResolution {
        let method: Components.Schemas.InputResolutionMethod = switch source.method {
        case .explicitPoint: .explicitPoint
        case .nativeElement: .nativeElement
        case .liveResolvedPoint: .liveResolvedPoint
        }
        return .init(
            method: method,
            point: source.point.map(normalizedPoint),
            endPoint: source.endPoint.map(normalizedPoint),
            frameInScreenPoints: source.frameInScreenPoints.map(screenRect),
            geometry: source.geometry.map { screenGeometry($0) },
            matchedBy: source.matchedBy.map(elementMatchKind),
        )
    }

    private static func actionTiming(
        _ source: TrailRuntime.ActionTiming,
    ) throws -> Components.Schemas.ActionTiming {
        try .init(
            queueNanoseconds: exactInt(source.queueNanoseconds, field: "queueNanoseconds"),
            resolutionNanoseconds: exactInt(
                source.resolutionNanoseconds,
                field: "resolutionNanoseconds",
            ),
            dispatchNanoseconds: exactInt(
                source.dispatchNanoseconds,
                field: "dispatchNanoseconds",
            ),
            totalNanoseconds: exactInt(source.totalNanoseconds, field: "totalNanoseconds"),
        )
    }

    private static func normalizedPoint(
        _ source: TrailRuntime.NormalizedPoint,
    ) -> Components.Schemas.NormalizedPoint {
        .init(x: source.x, y: source.y)
    }

    private static func applicationTarget(
        _ source: TrailRuntime.ApplicationTarget,
    ) -> Components.Schemas.ApplicationTarget {
        switch source {
        case .foreground:
            .init(kind: .foreground)
        case let .identifier(identifier):
            .init(kind: .identifier, identifier: identifier)
        }
    }

    private static func elementQuery(
        _ source: TrailRuntime.ElementQuery,
    ) -> Components.Schemas.ElementQuery {
        .init(
            value: source.value,
            label: source.label,
            accessibilityIdentifier: source.accessibilityIdentifier,
            role: source.role.map(perceptionRole),
            index: source.index,
            elementId: source.elementReference,
        )
    }

    private static func inputCompletionPolicy(
        _ source: Components.Schemas.InputCompletionPolicy,
    ) throws -> TrailRuntime.InputCompletionPolicy {
        guard let timeout = UInt64(exactly: source.timeoutMilliseconds),
              let poll = UInt64(exactly: source.pollIntervalMilliseconds),
              let quiet = UInt64(exactly: source.quietWindowMilliseconds),
              let visualThreshold = UInt16(exactly:
                  source.visualDifferenceThresholdPermille
                      ?? Int(SynchronizationLimits.defaultVisualDifferenceThresholdPermille))
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Synchronization timings must be zero or greater.",
            )
        }
        let mode: TrailRuntime.SynchronizationMode = switch source.mode {
        case .dispatch: .dispatch
        case .change: .change
        case .settled: .settled
        case .element: .element
        }
        let signal: TrailRuntime.SynchronizationSignal = switch source.signal ?? .semantic {
        case .semantic: .semantic
        case .visual: .visual
        case .semanticAndVisual: .semanticAndVisual
        }
        return try .init(
            mode: mode,
            signal: signal,
            applicationID: source.applicationId,
            timeoutMilliseconds: timeout,
            pollIntervalMilliseconds: poll,
            quietWindowMilliseconds: quiet,
            visualDifferenceThresholdPermille: visualThreshold,
        )
    }

    private static func observationReference(
        _ source: Components.Schemas.ObservationReference,
    ) throws -> TrailRuntime.ObservationReference {
        guard !source.sessionId.isEmpty,
              isCanonicalFingerprint(source.semanticFingerprint),
              let generation = UInt64(exactly: source.generation), generation > 0,
              let mutationSequence = UInt64(exactly: source.mutationSequence)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Observation provenance contains invalid integers.",
            )
        }
        return try .init(
            snapshotID: source.snapshotId,
            deviceID: DeviceID(validating: source.deviceId),
            applicationID: source.applicationId,
            sessionID: source.sessionId,
            generation: generation,
            mutationSequence: mutationSequence,
            semanticFingerprint: source.semanticFingerprint,
        )
    }

    private static func visualObservationReference(
        _ source: Components.Schemas.VisualObservationReference,
    ) throws -> TrailRuntime.VisualObservationReference {
        guard !source.sessionId.isEmpty,
              isCanonicalFingerprint(source.fingerprint),
              let generation = UInt64(exactly: source.generation), generation > 0,
              let mutationSequence = UInt64(exactly: source.mutationSequence),
              let epoch = UInt64(exactly: source.epoch), epoch > 0,
              let sequence = UInt64(exactly: source.sequence), sequence > 0
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Visual observation provenance contains invalid integers.",
            )
        }
        return try .init(
            deviceID: DeviceID(validating: source.deviceId),
            sessionID: source.sessionId,
            generation: generation,
            mutationSequence: mutationSequence,
            epoch: ScreenStreamEpoch(rawValue: epoch),
            sequence: sequence,
            fingerprint: source.fingerprint,
        )
    }

    private static func visualObservationReference(
        _ source: TrailRuntime.VisualObservationReference,
    ) throws -> Components.Schemas.VisualObservationReference {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "visualGeneration"),
            mutationSequence: exactInt(
                source.mutationSequence,
                field: "visualMutationSequence",
            ),
            epoch: exactInt(source.epoch.rawValue, field: "visualEpoch"),
            sequence: exactInt(source.sequence, field: "visualSequence"),
            fingerprint: source.fingerprint,
        )
    }

    private static func observationReference(
        _ source: TrailRuntime.ObservationReference,
    ) throws -> Components.Schemas.ObservationReference {
        try .init(
            snapshotId: source.snapshotID,
            deviceId: source.deviceID.rawValue,
            applicationId: source.applicationID,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            mutationSequence: exactInt(
                source.mutationSequence,
                field: "mutationSequence",
            ),
            semanticFingerprint: source.semanticFingerprint,
        )
    }

    private static func synchronizationResult(
        _ source: TrailRuntime.SynchronizationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
        perceptionProjection: Components.Schemas.PerceptionProjection = .canonical,
    ) throws -> Components.Schemas.SynchronizationResult {
        // An element wait reads the element itself: no baseline, and its final snapshot is best
        // effort on a surface other than Perception. Every other mode proves its signal, except a
        // `failed` one: an action dispatched and acknowledged whose generation retired afterwards
        // carries whatever was read before (`interruptedSynchronization`), possibly nothing. The
        // action happened, so the receipt says so instead of turning into a protocol error.
        guard source.mode == .element
            ? (source.element != nil || source.observationCount == 0)
            : source.terminal == .failed
            || ((!source.signal.includesSemantic
                || (source.baseline != nil && source.terminalSnapshot != nil))
            && (!source.signal.includesVisual
                || (source.visualBaseline != nil && source.terminalVisualObservation != nil)))
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Synchronization evidence does not match its declared signal.",
            )
        }
        let mode: Components.Schemas.SynchronizationMode = switch source.mode {
        case .dispatch: .dispatch
        case .change: .change
        case .settled: .settled
        case .element: .element
        }
        let terminal: Components.Schemas.SynchronizationTerminal = switch source.terminal {
        case .changed: .changed
        case .settled: .settled
        case .satisfied: .satisfied
        case .timedOut: .timedOut
        case .failed: .failed
        }
        let signal: Components.Schemas.SynchronizationSignal = switch source.signal {
        case .semantic: .semantic
        case .visual: .visual
        case .semanticAndVisual: .semanticAndVisual
        }
        let terminalSnapshot = source.terminalSnapshot.map { snapshot in
            perceptionProjection == .agent
                ? AgentPerceptionProjector().project(snapshot)
                : snapshot
        }
        return try .init(
            mode: mode,
            signal: signal,
            terminal: terminal,
            changed: source.changed,
            observationCount: source.observationCount,
            baseline: source.baseline.map(observationReference),
            terminalSnapshot: terminalSnapshot.map {
                try perceptionSnapshot(
                    $0,
                    correlationID: correlationID,
                    protocolVersion: selectedVersion,
                )
            },
            visualBaseline: source.visualBaseline.map(visualObservationReference),
            terminalVisualObservation: source.terminalVisualObservation.map {
                try visualObservationReference($0.reference)
            },
            timing: .init(
                firstChangeNanoseconds: source.timing.firstChangeNanoseconds.map {
                    try exactInt($0, field: "firstChangeNanoseconds")
                },
                settleNanoseconds: source.timing.settleNanoseconds.map {
                    try exactInt($0, field: "settleNanoseconds")
                },
                totalNanoseconds: exactInt(
                    source.timing.totalNanoseconds,
                    field: "synchronizationTotalNanoseconds",
                ),
            ),
            failureCode: source.failureCode.map(errorCode),
            element: source.element.map { elementWaitOutcome($0) },
        )
    }

    private static func elementWaitOutcome(
        _ source: TrailRuntime.ElementWaitOutcome,
    ) -> Components.Schemas.ElementWaitOutcome {
        let until: Components.Schemas.ElementWaitUntil = switch source.until {
        case .appears: .appears
        case .disappears: .disappears
        case .actionable: .actionable
        case .hasText: .hasText
        }
        let state: Components.Schemas.ElementWaitState = switch source.state {
        case .notFound: .notFound
        case .ambiguous: .ambiguous
        case .offscreen: .offscreen
        case .disabled: .disabled
        case .moving: .moving
        case .covered: .covered
        case .systemOverlay: .systemOverlay
        case .textMismatch: .textMismatch
        case .present: .present
        case .actionable: .actionable
        }
        return .init(
            until: until,
            satisfied: source.satisfied,
            state: state,
            matchedBy: source.matchedBy.map(elementMatchKind),
            textMatchedBy: source.textMatchedBy.map(elementMatchKind),
            candidateCount: source.candidateCount,
            element: source.element.map { element in
                .init(
                    accessibilityIdentifier: element.accessibilityIdentifier,
                    label: element.label,
                    title: element.title,
                    value: element.value,
                    role: element.role.map(perceptionRole),
                    frameInScreenPoints: element.frameInScreenPoints.map(screenRect),
                    enabled: element.enabled,
                    onScreen: element.onScreen,
                )
            },
            coveredBy: source.coveredBy,
            systemOwner: source.systemOwner,
        )
    }

    private static func elementMatchKind(
        _ source: TrailRuntime.ElementMatchKind,
    ) -> Components.Schemas.ElementMatchKind {
        switch source {
        case .exact: .exact
        case .tolerant: .tolerant
        }
    }

    private static func inputActionKind(
        _ source: TrailRuntime.InputActionKind,
    ) -> Components.Schemas.InputActionKind {
        switch source {
        case .tap: .tap
        case .doubleTap: .doubleTap
        case .longPress: .longPress
        case .swipe: .swipe
        case .drag: .drag
        case .type: ._type
        case .fill: .fill
        case .pressKey: .pressKey
        case .home: .home
        case .back: .back
        case .appSwitcher: .appSwitcher
        case .shake: .shake
        case .pressButton: .pressButton
        case .pinch: .pinch
        case .multiTouch: .multiTouch
        }
    }

    private static func inputScope(
        _ source: TrailRuntime.InputScope,
    ) -> Components.Schemas.InputScope {
        switch source {
        case .physical: .physical
        case .element: .element
        }
    }

    private static func inputKeyModifierWire(
        _ source: TrailRuntime.InputKeyModifier,
    ) -> Components.Schemas.InputKeyModifier {
        switch source {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }

    private static func inputKeyModifier(
        _ source: Components.Schemas.InputKeyModifier,
    ) -> TrailRuntime.InputKeyModifier {
        switch source {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }

    private static func inputKey(
        _ source: TrailRuntime.InputKey,
    ) -> Components.Schemas.InputKey {
        switch source {
        case .return: ._return
        case .deleteBackward: .deleteBackward
        case .tab: .tab
        case .escape: .escape
        case .space: .space
        case .arrowUp: .arrowUp
        case .arrowDown: .arrowDown
        case .arrowLeft: .arrowLeft
        case .arrowRight: .arrowRight
        }
    }

    private static func inputKey(
        _ source: Components.Schemas.InputKey,
    ) -> TrailRuntime.InputKey {
        switch source {
        case ._return: .return
        case .deleteBackward: .deleteBackward
        case .tab: .tab
        case .escape: .escape
        case .space: .space
        case .arrowUp: .arrowUp
        case .arrowDown: .arrowDown
        case .arrowLeft: .arrowLeft
        case .arrowRight: .arrowRight
        }
    }

    private static func savedDeepLink(
        _ source: TrailRuntime.SavedDeepLink
    ) -> Components.Schemas.SavedDeepLink {
        .init(
            id: source.id,
            applicationId: source.applicationID,
            name: source.name,
            url: source.url.absoluteString,
            createdAt: source.createdAt
        )
    }

    private static func applicationSurface(
        _ source: TrailRuntime.ApplicationSurface
    ) -> (Components.Schemas.ApplicationContextSurface, String?) {
        switch source {
        case let .application(applicationID): (.application, applicationID)
        case .home: (.home, nil)
        case .systemUI: (.systemUi, nil)
        case .unknown: (.unknown, nil)
        }
    }

    private static func applicationContextHealth(
        _ source: TrailRuntime.ApplicationContextHealth
    ) -> Components.Schemas.ApplicationContextHealth {
        switch source {
        case .starting: .starting
        case .healthy: .healthy
        case .recovering: .recovering
        case .pullOnly: .pullOnly
        case .stopped: .stopped
        }
    }

    private static func applicationPresence(
        _ source: TrailRuntime.ApplicationPresenceSnapshot,
    ) throws -> Components.Schemas.ApplicationPresenceSnapshot {
        let (observedSurface, observedApplicationID) = applicationSurface(source.observedSurface)
        let presence = applicationPresence(source.presence)
        let origin: Components.Schemas.ApplicationPresenceOrigin = switch source.origin {
        case .observed: .observed
        case .inferred: .inferred
        case .preserved: .preserved
        case .unresolved: .unresolved
        }
        return try .init(
            targetApplicationId: source.targetApplicationID,
            targetApplicationInstanceId: source.targetApplicationInstanceID,
            presence: presence,
            observedSurface: observedSurface,
            observedApplicationId: observedApplicationID,
            origin: origin,
            hint: try source.hint.map { hint in
                try .init(
                    applicationId: hint.applicationID,
                    instanceId: hint.instanceID,
                    revision: .init(
                        generation: exactInt64(hint.revision.generation, field: "hint.generation"),
                        sequence: exactInt64(hint.revision.sequence, field: "hint.sequence")
                    ),
                    observedAtMonotonicNanoseconds: exactInt64(
                        hint.observedAtMonotonicNanoseconds,
                        field: "hint.observedAtMonotonicNanoseconds"
                    )
                )
            },
            revision: .init(
                generation: exactInt64(source.revision.generation, field: "presence.generation"),
                sequence: exactInt64(source.revision.sequence, field: "presence.sequence")
            ),
            observedAtMonotonicNanoseconds: exactInt64(
                source.observedAtMonotonicNanoseconds,
                field: "presence.observedAtMonotonicNanoseconds"
            ),
            relaunched: source.relaunched
        )
    }

    private static func performanceMemory(
        _ source: TrailTools.PerformanceMemoryMetrics
    ) throws -> Components.Schemas.PerformanceMemoryMetrics {
        try .init(
            physicalFootprintBytes: source.physicalFootprintBytes.map { try exactInt($0, field: "physicalFootprintBytes") },
            peakPhysicalFootprintBytes: source.peakPhysicalFootprintBytes.map { try exactInt($0, field: "peakPhysicalFootprintBytes") },
            virtualMemoryBytes: source.virtualMemoryBytes.map { try exactInt($0, field: "virtualMemoryBytes") },
            wiredMemoryBytes: source.wiredMemoryBytes.map { try exactInt($0, field: "wiredMemoryBytes") },
            totalPSSBytes: source.totalPSSBytes.map { try exactInt($0, field: "totalPSSBytes") },
            javaHeapBytes: source.javaHeapBytes.map { try exactInt($0, field: "javaHeapBytes") },
            nativeHeapBytes: source.nativeHeapBytes.map { try exactInt($0, field: "nativeHeapBytes") },
            graphicsBytes: source.graphicsBytes.map { try exactInt($0, field: "graphicsBytes") },
            codeBytes: source.codeBytes.map { try exactInt($0, field: "codeBytes") },
            stackBytes: source.stackBytes.map { try exactInt($0, field: "stackBytes") },
            systemBytes: source.systemBytes.map { try exactInt($0, field: "systemBytes") }
        )
    }

    private static func performanceProcess(
        _ source: TrailTools.PerformanceProcessMetrics
    ) -> Components.Schemas.PerformanceProcessMetrics {
        .init(
            threadCount: source.threadCount,
            runningThreadCount: source.runningThreadCount,
            fileDescriptorCount: source.fileDescriptorCount
        )
    }

    private static func performanceDiskIO(
        _ source: TrailTools.PerformanceDiskIOMetrics
    ) throws -> Components.Schemas.PerformanceDiskIOMetrics {
        try .init(
            readBytes: source.readBytes.map { try exactInt($0, field: "readBytes") },
            writtenBytes: source.writtenBytes.map { try exactInt($0, field: "writtenBytes") },
            readBytesPerSecond: source.readBytesPerSecond,
            writtenBytesPerSecond: source.writtenBytesPerSecond
        )
    }

    private static func performanceNetwork(
        _ source: TrailTools.PerformanceNetworkMetrics
    ) -> Components.Schemas.PerformanceNetworkMetrics {
        .init(
            receivedBytesPerSecond: source.receivedBytesPerSecond,
            sentBytesPerSecond: source.sentBytesPerSecond,
            openSocketCount: source.openSocketCount,
            establishedConnectionCount: source.establishedConnectionCount
        )
    }

    private static func performanceFrames(
        _ source: TrailTools.PerformanceFrameMetrics
    ) -> Components.Schemas.PerformanceFrameMetrics {
        .init(
            jankPercent: source.jankPercent,
            droppedFrameCount: source.droppedFrameCount,
            totalFrameCount: source.totalFrameCount,
            p50Milliseconds: source.p50Milliseconds,
            p90Milliseconds: source.p90Milliseconds,
            p95Milliseconds: source.p95Milliseconds,
            p99Milliseconds: source.p99Milliseconds,
            frameDeadlineMilliseconds: source.frameDeadlineMilliseconds,
            refreshRateHz: source.refreshRateHz
        )
    }

    private static func performanceHang(
        _ source: TrailTools.PerformanceHangMetrics
    ) -> Components.Schemas.PerformanceHangMetrics {
        let state: Components.Schemas.PerformanceHangState = switch source.state {
        case .responsive: .responsive
        case .stale: .stale
        case .hung: .hung
        }
        return .init(
            state: state,
            observedStallMilliseconds: source.observedStallMilliseconds,
            reasonCode: source.reasonCode
        )
    }

    private static func locationCoordinates(
        _ source: TrailTools.LocationCoordinates
    ) -> Components.Schemas.LocationCoordinates {
        .init(latitude: source.latitude, longitude: source.longitude)
    }

    private static func locationTravelMode(
        _ source: TrailTools.LocationTravelMode
    ) -> Components.Schemas.LocationTravelMode {
        switch source {
        case .walk: .walk
        case .run: .run
        case .bike: .bike
        case .car: .car
        }
    }

    private static func locationPlace(
        _ source: TrailTools.SavedLocationPlace
    ) -> Components.Schemas.SavedLocationPlace {
        .init(
            id: source.id.uuidString,
            name: source.name,
            detail: source.detail,
            coordinates: locationCoordinates(source.coordinates),
            placeId: source.placeID,
            pinned: source.pinned,
            lastUsedAt: source.lastUsedAt,
            createdAt: source.createdAt,
            updatedAt: source.updatedAt
        )
    }

    private static func locationPlaceValue(
        _ source: TrailTools.LocationPlace
    ) -> Components.Schemas.LocationPlace {
        .init(
            name: source.name,
            detail: source.detail,
            coordinates: locationCoordinates(source.coordinates),
            placeId: source.placeID
        )
    }

    private static func locationTripFailureReason(
        _ source: TrailTools.LocationTripFailureReason
    ) -> Components.Schemas.LocationTripFailureReason {
        switch source {
        case .noRoute: .noRoute
        case .placeNotFound: .placeNotFound
        case .originUnknown: .originUnknown
        case .geoUnavailable: .geoUnavailable
        case .device: .device
        }
    }

    private static func locationTripPhase(
        _ source: TrailTools.LocationTripPhase
    ) -> Components.Schemas.LocationTripPhase {
        switch source {
        case .idle: .idle
        case .routing: .routing
        case .playing: .playing
        case .paused: .paused
        case .stopped: .stopped
        case .completed: .completed
        case .failed: .failed
        }
    }

    private static func hostCameraAuthorization(
        _ source: TrailTools.HostCameraAuthorizationState
    ) -> Components.Schemas.HostCameraAuthorizationState {
        switch source {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        case .notApplicable: .notApplicable
        }
    }

    private static func hostCameraKind(
        _ source: TrailTools.HostCameraKind
    ) -> Components.Schemas.HostCameraKind {
        switch source {
        case .builtIn: .builtIn
        case .external: .external
        case .continuity: .continuity
        case .deskView: .deskView
        case .virtual: .virtual
        case .unknown: .unknown
        }
    }

    private static func exactInt64(_ source: UInt64, field: String) throws -> Int64 {
        guard let value = Int64(exactly: source) else {
            throw TrailError(
                code: .internal,
                message: "Output provenance is not representable on this host.",
                details: [.init(key: "field", value: field)]
            )
        }
        return value
    }

    private static func exactInt(_ source: UInt64, field: String) throws -> Int {
        guard let value = Int(exactly: source) else {
            throw TrailError(
                code: .internal,
                message: "Output provenance is not representable on this host.",
                details: [.init(key: "field", value: field)],
            )
        }
        return value
    }

    static func diagnostic(
        _ source: SafeDiagnostic,
    ) -> Components.Schemas.SafeDiagnostic {
        .init(
            code: source.code,
            message: source.message,
            fields: source.fields.isEmpty ? nil : source.fields.map {
                .init(key: $0.key, value: $0.value)
            },
        )
    }

    private static func device(
        _ source: TrailRuntime.DeviceDescriptor,
        reference: String,
        holder: Components.Schemas.DeviceHolder? = nil,
    ) -> Components.Schemas.DeviceDescriptor {
        let platform: Components.Schemas.DevicePlatform = switch source.platform {
        case .iOS: .ios
        case .android: .android
        }
        let environment: Components.Schemas.DeviceEnvironment = switch source.environment {
        case .simulator: .simulator
        case .emulator: .emulator
        case .physical: .physical
        }
        let observedState: Components.Schemas.DeviceObservedState = switch source.observedState {
        case .stopped: .stopped
        case .started: .started
        case .transitioning: .transitioning
        case .unavailable: .unavailable
        case .unknown: .unknown
        }
        return .init(
            deviceId: source.deviceID.rawValue,
            reference: reference,
            platform: platform,
            environment: environment,
            name: source.name,
            runtime: source.runtime,
            hardwareModel: source.hardwareModel,
            modelName: source.modelName,
            manufacturer: source.manufacturer,
            observedState: observedState,
            bootIdentity: source.bootIdentity,
            sessionReadiness: sessionReadiness(source.sessionReadiness),
            diagnostic: source.diagnostic.map(diagnostic),
            physicalConnection: source.physicalConnection.map(physicalConnection),
            observedMonotonicNanoseconds: Int(clamping: source.observedMonotonicNanoseconds),
            holder: holder,
        )
    }

    private static func physicalConnection(
        _ source: TrailRuntime.PhysicalDeviceConnection,
    ) -> Components.Schemas.PhysicalDeviceConnection {
        .init(
            transports: source.transports.map(deviceTransport),
            activeTransport: deviceTransport(source.activeTransport),
            hardwareModel: source.hardwareModel,
            wirelessSetUp: source.wirelessSetUp,
            networkAddress: source.networkAddress,
        )
    }

    private static func devicePresence(
        _ source: TrailRuntime.DevicePresence,
    ) -> Components.Schemas.DevicePresence {
        switch source {
        case .connected: .connected
        case .disconnected: .disconnected
        }
    }

    private static func deviceDisplayState(
        _ source: TrailRuntime.DeviceDisplayState,
    ) -> Components.Schemas.DeviceDisplayState {
        switch source {
        case .starting: .starting
        case .stopping: .stopping
        case .off: .off
        case .disconnected: .disconnected
        case .inUseByOtherTrail: .inUseByOtherTrail
        case .needsAttention: .needsAttention
        case .connected: .connected
        case .on: .on
        case .opening: .opening
        case .inUse: .inUse
        case .failed: .failed
        case .reconnecting: .reconnecting
        }
    }

    private static func deviceUsage(
        _ source: DeviceUsageProjection,
    ) -> Components.Schemas.DeviceUsage {
        .init(
            state: deviceUsageState(source.usage.state),
            requested: source.usage.requested,
            activeOperations: source.usage.activeOperations,
            failureCode: source.usage.failureCode.map { errorCode($0) },
            failureReason: source.usage.failureReason,
            clients: source.clients.map {
                .init(
                    kind: clientKind($0.author.kind),
                    instanceId: $0.author.instanceID,
                    name: $0.author.name,
                    active: $0.active
                )
            }
        )
    }

    static func deviceUsageState(_ source: DeviceUsageState) -> Components.Schemas.DeviceUsageState {
        switch source {
        case .free: .free
        case .opening: .opening
        case .inUse: .inUse
        case .reconnecting: .reconnecting
        case .failed: .failed
        }
    }

    /// `POST /v0/device-uses`.
    static func deviceUse(
        deviceID: DeviceID,
        projection: DeviceUsageProjection,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceUseResponse {
        .init(
            deviceId: deviceID.rawValue,
            usage: deviceUsage(projection),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    /// `POST /v0/device-use-releases`.
    static func deviceUseRelease(
        deviceID: DeviceID,
        released: Bool,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceUseReleaseResponse {
        .init(
            deviceId: deviceID.rawValue,
            released: released,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    /// `GET /v0/physical-device-preferences`, its change, and the `physicalDevicePreferences` topic.
    static func physicalDevicePreferences(
        _ source: PhysicalDevicePreferences,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion
    ) -> Components.Schemas.PhysicalDevicePreferencesResponse {
        .init(
            turnOnWirelessWhenPlugged: source.turnOnWirelessWhenPlugged,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion)
        )
    }

    private static func deviceTransport(
        _ source: TrailRuntime.DeviceTransport,
    ) -> Components.Schemas.DeviceTransport {
        switch source {
        case .usb: .usb
        case .network: .network
        }
    }

    private static func sessionReadiness(
        _ source: TrailRuntime.SessionReadiness,
    ) -> Components.Schemas.SessionReadiness {
        switch source {
        case .notProbed: .notProbed
        case .probing: .probing
        case .ready: .ready
        case .failed: .failed
        }
    }

    private static func sessionState(
        _ source: SessionLifecycleState,
    ) -> Components.Schemas.SessionState {
        switch source {
        case .creating: .creating
        case .ready: .ready
        case .retiring: .retiring
        case .quarantined: .quarantined
        }
    }

    private static func sessionHealth(
        _ source: TrailRuntime.SessionHealth,
    ) -> Components.Schemas.SessionHealth {
        switch source {
        case .healthy: .healthy
        case .degraded: .degraded
        case .failed: .failed
        case .unknown: .unknown
        }
    }

    private static func owner(
        _ source: SessionOwnerSnapshot,
    ) -> Components.Schemas.SessionOwner {
        .init(
            ownerId: source.ownerID,
            clientKind: clientKind(source.clientKind),
            clientInstanceId: source.clientInstanceID,
            operation: source.operation,
            correlationId: source.correlationID,
            acquiredMonotonicNanoseconds: Int(clamping: source.acquiredMonotonicNanoseconds),
            clientName: source.clientName,
        )
    }

    /// Who uses one device, plus its current single-agent exclusive controller if any.
    static func deviceDrivers(
        _ drivers: [DeviceDriverPresence.Driver],
        controller: DeviceControlHolder? = nil,
        deviceID: DeviceID
    ) -> Components.Schemas.DeviceDriversResponse {
        .init(
            deviceId: deviceID.rawValue,
            drivers: drivers.map {
                .init(
                    client: clientAuthor($0.author),
                    active: $0.active,
                    sinceMonotonicNanoseconds: Int(clamping: $0.sinceMonotonicNanoseconds)
                )
            },
            controller: controller.map(deviceDriver(_:))
        )
    }

    static func deviceDriver(_ holder: DeviceControlHolder) -> Components.Schemas.DeviceDriver {
        .init(
            client: .init(
                kind: clientKind(holder.clientKind),
                instanceId: holder.clientInstanceID,
                name: holder.clientName
            ),
            active: holder.active,
            sinceMonotonicNanoseconds: Int(clamping: holder.sinceMonotonicNanoseconds)
        )
    }

    static func deviceControl(
        deviceID: DeviceID,
        controller: DeviceControlHolder?,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceControlResponse {
        .init(
            deviceId: deviceID.rawValue,
            controller: controller.map(deviceDriver(_:)),
            metadata: metadata(correlationID: correlationID, protocolVersion: protocolVersion)
        )
    }

    static func deviceControlRelease(
        deviceID: DeviceID,
        previousController: DeviceControlHolder?,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.DeviceControlReleaseResponse {
        .init(
            deviceId: deviceID.rawValue,
            released: previousController != nil,
            previousController: previousController.map(deviceDriver(_:)),
            metadata: metadata(correlationID: correlationID, protocolVersion: protocolVersion)
        )
    }

    /// The client behind an owner or a touch.
    static func clientAuthor(_ source: ScreenTouchAuthor) -> Components.Schemas.ClientAuthor {
        .init(kind: clientKind(source.kind), instanceId: source.instanceID, name: source.name)
    }

    static func clientKind(
        _ source: SessionClientKind,
    ) -> Components.Schemas.ClientKind {
        switch source {
        case .cli: .cli
        case .desktop: .desktop
        case .mcp: .mcp
        case .remote: .remote
        case .test: .test
        case .unknown: .unknown
        case .daemon: .daemon
        }
    }

    private static func claim(
        _ source: SessionClaimSnapshot,
    ) -> Components.Schemas.SessionClaim {
        let kind: Components.Schemas.SessionClaim.KindPayload = switch source.kind {
        case .runnerMaintenance: .runnerMaintenance
        case .interactiveInput: .interactiveInput
        case .scenarioRun: .scenarioRun
        }
        return .init(claimId: source.claimID, kind: kind, ownerId: source.ownerID)
    }

    private static func statusCode(for code: TrailErrorCode) -> Int {
        switch code {
        case .invalidArgument: 400
        case .unauthenticated: 401
        case .forbidden: 403
        case .deviceNotFound, .applicationNotInstalled, .targetNotFound,
             .scrollContainerNotFound: 404
        case .deviceAmbiguous,
             .deviceChanged,
             .deviceIdentityConflict,
             .applicationNotForeground,
             .applicationContextChanged,
             .applicationNotRunning,
             .applicationCrashed,
             .applicationNotResponding,
             .targetAmbiguous,
             .targetNotActionable,
             .systemOverlayPresent,
             .simulatorFeatureDisabled,
             .screenReaderStateMismatch,
             .claimConflict,
             .deviceControlConflict,
             .deviceInUse,
             .deviceInUseByThisTrail,
             .confirmationRequired,
             .licenseRequired,
             .sessionStale,
             .observationStale,
             .cancelled:
            409
        case .protocolMismatch: 426
        case .inputUnsupported, .unsupportedCaptureFormat: 422
        case .actionOutcomeUnknown: 502
        case .timeout: 504
        case .daemonUnavailable,
             .hostTransportUnavailable,
             .deviceNotReady,
             .capabilityUnavailable,
             .runnerBuildFailed,
             .runnerInstallFailed,
             .runnerUnavailable,
             .runnerIncompatible:
            503
        case .internal: 500
        }
    }

    private static func isCanonicalFingerprint(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 64 && bytes.allSatisfy {
            (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0)
                || (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains($0)
        }
    }
}

// MARK: - Regional

extension DaemonWireMapper {
    static func regionalSettingsResponse(
        _ source: RegionalSettingsResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.RegionalSettingsResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            settings: regionalSettings(source.settings),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func regionalChangeResponse(
        _ source: RegionalMutationResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.RegionalChangeResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            settings: regionalSettings(source.settings),
            pending: regionalChanges(source.pending),
            effect: regionalEffect(source.effect),
            receipt: .init(
                restartedHomeScreen: source.receipt.restartedHomeScreen,
                relaunchedApplicationId: source.receipt.relaunchedApplicationID,
            ),
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    static func regionalPreviewResponse(
        _ source: RegionalPreviewResult,
        correlationID: String,
        protocolVersion selectedVersion: ProtocolVersion,
    ) throws -> Components.Schemas.RegionalChangeResponse {
        try .init(
            deviceId: source.deviceID.rawValue,
            sessionId: source.sessionID,
            generation: exactInt(source.generation, field: "generation"),
            settings: regionalSettings(source.settings),
            pending: regionalChanges(source.pending),
            effect: regionalEffect(source.effect),
            receipt: nil,
            metadata: metadata(correlationID: correlationID, protocolVersion: selectedVersion),
        )
    }

    /// The wire change set as the core's, validated there (an invalid clock or zone is refused
    /// with invalidArgument before the device is touched).
    static func regionalChanges(_ source: Components.Schemas.RegionalChanges) throws -> RegionalChanges {
        try RegionalChanges(
            languages: source.languages,
            region: source.region,
            timeZone: source.timeZone.map(regionalTimeZone),
            clock: source.clock.map(regionalClock)
        )
    }

    static func regionalSettings(
        _ source: RegionalSettings,
    ) throws -> Components.Schemas.RegionalSettings {
        .init(
            languages: source.languages,
            region: source.region,
            timeZone: regionalTimeZone(source.timeZone),
            effectiveTimeZone: source.effectiveTimeZone,
            clock: regionalClock(source.clock),
            deviceTime: source.deviceTime,
            capabilities: .init(
                platform: try regionalPlatform(source.capabilities.platform),
                regionIsIndependent: source.capabilities.regionIsIndependent,
                timeModes: source.capabilities.timeModes.map(regionalTimeMode),
                homeScreenRestartFields: source.capabilities.homeScreenRestartFields.map(regionalField),
                applicationRelaunchFields: source.capabilities.applicationRelaunchFields.map(regionalField),
                supported: source.capabilities.supported.map {
                        .init(
                            languages: $0.languages,
                            regions: $0.regions,
                            languageRegions: $0.languageRegions?.map { .init(language: $0.language, regions: $0.regions) },
                            timeZones: $0.timeZones
                        )
                    },
                readOnlyFields: source.capabilities.readOnlyFields.map(regionalField)
            ),
        )
    }

    private static func regionalChanges(_ source: RegionalChanges) -> Components.Schemas.RegionalChanges {
        .init(
            languages: source.languages,
            region: source.region,
            timeZone: source.timeZone.map(regionalTimeZone),
            clock: source.clock.map(regionalClock),
        )
    }

    private static func regionalEffect(_ source: RegionalEffect) -> Components.Schemas.RegionalEffect {
        .init(
            restartsHomeScreen: source.restartsHomeScreen,
            relaunchesApplication: source.relaunchesApplication,
        )
    }

    private static func regionalTimeZone(_ source: RegionalTimeZone) -> Components.Schemas.RegionalTimeZone {
        switch source {
        case .automatic: .init(automatic: true)
        case .identifier(let identifier): .init(identifier: identifier)
        }
    }

    private static func regionalTimeZone(_ source: Components.Schemas.RegionalTimeZone) throws -> RegionalTimeZone {
        switch (source.automatic, source.identifier) {
        case (true, nil): .automatic
        case (nil, let identifier?), (false, let identifier?): .identifier(identifier)
        default:
            throw TrailError(
                code: .invalidArgument,
                message: "A time zone is either automatic or an IANA identifier.",
            )
        }
    }

    private static func regionalClock(_ source: RegionalClock) -> Components.Schemas.RegionalClock {
        .init(mode: regionalTimeMode(source.mode), customTime: source.customTime)
    }

    private static func regionalClock(_ source: Components.Schemas.RegionalClock) throws -> RegionalClock {
        let mode: RegionalTimeMode = switch source.mode {
        case .automatic: .automatic
        case .statusBar: .statusBar
        case .application: .application
        case .manual: .manual
        }
        return try RegionalClock(mode: mode, customTime: source.customTime)
    }

    private static func regionalField(_ source: RegionalField) -> Components.Schemas.RegionalField {
        switch source {
        case .languages: .languages
        case .region: .region
        case .timeZone: .timeZone
        case .applicationTime: .applicationTime
        }
    }

    private static func regionalTimeMode(_ source: RegionalTimeMode) -> Components.Schemas.RegionalTimeMode {
        switch source {
        case .automatic: .automatic
        case .statusBar: .statusBar
        case .application: .application
        case .manual: .manual
        }
    }

    private static func regionalPlatform(
        _ source: RegionalPlatform,
    ) throws -> Components.Schemas.RegionalPlatform {
        switch source {
        case .iOSSimulator: .iOSSimulator
        case .androidEmulator: .androidEmulator
        case .androidDevice: .androidDevice
        case .iOSDevice: .iOSDevice
        }
    }
}
