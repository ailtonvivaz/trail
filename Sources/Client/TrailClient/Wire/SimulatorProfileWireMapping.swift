import Foundation
import TrailAPITypes

/// Maps the generated Simulator profile payloads into the client's own models.
enum SimulatorProfileWireMapper {
    static func catalog(
        _ source: Components.Schemas.SimulatorProfileCatalogResponse
    ) -> TrailSimulatorProfileCatalog {
        TrailSimulatorProfileCatalog(
            version: source.version,
            validatedRuntimeBuilds: source.validatedRuntimeBuilds,
            features: source.features.map {
                TrailSimulatorFeature(
                    id: $0.id,
                    group: $0.group,
                    requires: $0.requires,
                    labels: $0.labels,
                    hidden: $0.hidden,
                    absenceProves: $0.absenceProves,
                    isDeviceFeature: $0.device
                )
            }
        )
    }

    static func profile(
        _ source: Components.Schemas.SimulatorProfileResponse
    ) -> TrailSimulatorProfile {
        TrailSimulatorProfile(
            slimEnabled: source.slimEnabled,
            deviceID: source.deviceId,
            settings: source.settings.map(settings),
            state: source.state.map(state),
            notices: source.notices.map(notice),
            homeLayout: source.homeLayout.map {
                TrailSimulatorHomeLayout(
                    appleWidgets: $0.appleWidgets,
                    pending: $0.pending.flatMap { TrailSimulatorHomeLayoutChange(rawValue: $0.rawValue) },
                    canRestore: $0.canRestore,
                    appleWidgetsFootprintBytes: $0.appleWidgetsFootprintBytes.map { UInt64(max(0, $0)) }
                )
            },
            application: source.application.map {
                TrailSimulatorApplicationFeatures(
                    bundleID: $0.bundleId,
                    features: $0.features.map { .init(feature: $0.feature, evidence: $0.evidence) }
                )
            }
        )
    }

    static func measurement(
        _ source: Components.Schemas.SimulatorProfileMeasurementResponse
    ) -> TrailSimulatorMeasurement {
        TrailSimulatorMeasurement(
            deviceID: source.deviceId,
            booted: source.booted,
            processCount: source.processCount,
            physicalFootprintBytes: source.physicalFootprintBytes.map { UInt64(max(0, $0)) },
            heaviest: source.heaviest.map {
                TrailSimulatorProcess(
                    pid: $0.pid,
                    name: $0.name,
                    physicalFootprintBytes: UInt64(max(0, $0.physicalFootprintBytes))
                )
            },
            hostLoadAverage1m: source.hostLoadAverage1m,
            hostSwapUsedBytes: UInt64(max(0, source.hostSwapUsedBytes))
        )
    }

    static func settings(
        _ source: Components.Schemas.SimulatorProfileSettings
    ) -> TrailSimulatorProfileSettings {
        TrailSimulatorProfileSettings(
            slimEnabled: source.slimEnabled,
            enabledFeatures: source.enabledFeatures,
            disabledFeatures: source.disabledFeatures,
            keepLabels: source.keepLabels
        )
    }

    static func state(
        _ source: Components.Schemas.SimulatorProfileState
    ) -> TrailSimulatorProfileState {
        TrailSimulatorProfileState(
            condition: condition(source.condition),
            phase: source.phase.map(phase),
            desiredDisabled: source.desiredDisabled,
            effectiveDisabled: source.effectiveDisabled,
            lost: source.lost,
            runningButDisabled: source.runningButDisabled,
            missingInRuntime: source.missingInRuntime,
            liveEnabledFeatures: source.liveEnabledFeatures.map {
                TrailSimulatorFeatureEnablement(
                    feature: $0.feature,
                    reason: $0.reason,
                    decidedAt: $0.decidedAt
                )
            },
            catalogVersion: source.catalogVersion,
            runtimeBuild: source.runtimeBuild
        )
    }

    static func notice(
        _ source: Components.Schemas.SimulatorFeatureNotice
    ) -> TrailSimulatorFeatureNotice {
        TrailSimulatorFeatureNotice(
            feature: source.feature,
            origin: source.origin == .action ? .action : .application,
            bundleID: source.bundleId,
            evidence: source.evidence,
            raisedAt: source.raisedAt
        )
    }

    static func condition(
        _ source: Components.Schemas.SimulatorProfileCondition
    ) -> TrailSimulatorProfileCondition {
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
        _ source: Components.Schemas.SimulatorProfilePhase
    ) -> TrailSimulatorProfilePhase {
        switch source {
        case .boot: .boot
        case .live: .live
        }
    }
}
