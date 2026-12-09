import Foundation
import TrailRuntime
import TrailAPITypes

/// Turns the Simulator profile into the wire's vocabulary and back.
///
/// The labels travel raw. A surface shows features, but a report, a Capture stamp or a bug
/// filed against Trail needs the exact labels the guest was told about.
enum DaemonSimulatorProfileWire {
    // MARK: - Out

    static func catalog(
        _ summary: SimulatorProfileCatalogSummary,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.SimulatorProfileCatalogResponse {
        .init(
            version: summary.version,
            validatedRuntimeBuilds: summary.validatedRuntimeBuilds,
            features: summary.features.map {
                .init(
                    id: $0.id.rawValue,
                    group: $0.group,
                    requires: $0.requires.map(\.rawValue),
                    labels: $0.labels,
                    hidden: $0.hidden,
                    absenceProves: $0.absenceProves,
                    device: $0.isDeviceFeature
                )
            },
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func profile(
        _ report: DaemonSimulatorProfileReport,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.SimulatorProfileResponse {
        .init(
            slimEnabled: report.config.isSlimEnabled,
            deviceId: report.deviceID?.rawValue,
            settings: report.settings.map(settings),
            state: report.state.map(state),
            notices: report.notices.map(notice),
            homeLayout: report.homeLayout.map(homeLayout),
            application: report.application.map { application in
                .init(
                    bundleId: application.bundleID,
                    features: application.evidence.map {
                        .init(feature: $0.feature.rawValue, evidence: $0.evidence)
                    }
                )
            },
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func homeLayout(_ status: SimulatorHomeLayoutStatus) -> Components.Schemas.SimulatorHomeLayout {
        .init(
            appleWidgets: status.appleWidgets,
            pending: status.pending.map { change in
                switch change {
                case .clearAppleWidgets: .clearAppleWidgets
                case .restore: .restore
                }
            },
            canRestore: status.canRestore,
            appleWidgetsFootprintBytes: status.appleWidgetsFootprintBytes.map { Int64($0) }
        )
    }

    static func measurement(
        _ measurement: SimulatorProfileMeasurement,
        deviceID: DeviceID,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.SimulatorProfileMeasurementResponse {
        .init(
            deviceId: deviceID.rawValue,
            booted: measurement.isBooted,
            processCount: measurement.processCount,
            physicalFootprintBytes: measurement.physicalFootprintBytes.map(Int.init),
            heaviest: measurement.heaviest.map {
                .init(
                    pid: Int($0.pid),
                    name: $0.name,
                    physicalFootprintBytes: Int($0.physicalFootprintBytes)
                )
            },
            hostLoadAverage1m: measurement.hostLoadAverage1m,
            hostSwapUsedBytes: Int(measurement.hostSwapUsedBytes),
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func settings(
        _ source: SimulatorProfileSettings
    ) -> Components.Schemas.SimulatorProfileSettings {
        .init(
            slimEnabled: source.isSlimEnabled,
            enabledFeatures: source.enabledFeatures.map(\.rawValue).sorted(),
            disabledFeatures: source.disabledFeatures.map(\.rawValue).sorted(),
            keepLabels: source.keepLabels.sorted()
        )
    }

    static func state(
        _ source: SimulatorProfileState
    ) -> Components.Schemas.SimulatorProfileState {
        .init(
            condition: condition(source.condition),
            phase: source.phase.map(phase),
            desiredDisabled: source.desiredDisabled,
            effectiveDisabled: source.effectiveDisabled,
            lost: source.lost,
            runningButDisabled: source.runningButDisabled,
            missingInRuntime: source.missingInRuntime,
            liveEnabledFeatures: source.liveEnabledFeatures.map {
                .init(
                    feature: $0.feature.rawValue,
                    reason: $0.reason,
                    decidedAt: $0.decidedAt
                )
            },
            catalogVersion: source.catalogVersion,
            runtimeBuild: source.runtimeBuild
        )
    }

    static func notice(
        _ source: SimulatorFeatureNotice
    ) -> Components.Schemas.SimulatorFeatureNotice {
        switch source.origin {
        case let .action(action):
            .init(
                feature: source.feature.rawValue,
                origin: .action,
                evidence: action,
                raisedAt: source.raisedAt
            )
        case let .application(bundleID, evidence):
            .init(
                feature: source.feature.rawValue,
                origin: .application,
                bundleId: bundleID,
                evidence: evidence,
                raisedAt: source.raisedAt
            )
        }
    }

    static func condition(
        _ source: SimulatorProfileCondition
    ) -> Components.Schemas.SimulatorProfileCondition {
        switch source {
        case .stock: .stock
        case .slim: .slim
        case .undoing: .undoing
        case .ineffective: .ineffective
        case .unsupportedRuntime: .unsupportedRuntime
        case .foreignOverrides: .foreignOverrides
        }
    }

    static func phase(
        _ source: SimulatorProfilePhase
    ) -> Components.Schemas.SimulatorProfilePhase {
        switch source {
        case .boot: .boot
        case .live: .live
        }
    }

    // MARK: - In

    /// A change request names exactly one operation, and each operation has what it needs.
    static func requireFeature(
        _ raw: String?,
        operation: Components.Schemas.SimulatorProfileChangeOperation
    ) throws -> SimulatorFeatureID {
        guard let raw, !raw.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "This Simulator profile change needs the feature to act on.",
                details: [.init(key: "operation", value: operation.rawValue)]
            )
        }
        return SimulatorFeatureID(raw)
    }

    static func requireDeviceSelector(
        _ raw: String?,
        operation: Components.Schemas.SimulatorProfileChangeOperation
    ) throws -> String {
        guard let raw, !raw.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "This Simulator profile change needs the device it applies to.",
                details: [.init(key: "operation", value: operation.rawValue)]
            )
        }
        return raw
    }
}
