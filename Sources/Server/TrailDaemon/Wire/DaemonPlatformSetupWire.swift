import Foundation
import TrailRuntime
import TrailAPITypes

/// Wire shape of platform setup (`/v0/platform-setup*`, topic `platformSetup`).
///
/// Every enum travels as its Swift raw value, which the OpenAPI enums repeat; the exhaustive
/// round trip in `DaemonPlatformSetupWireTests` fails when the two drift.
enum DaemonPlatformSetupWire {
    static func response(
        _ snapshot: PlatformSetupSnapshot,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.PlatformSetupResponse {
        .init(
            platforms: snapshot.platforms.map(entry),
            disk: .init(freeBytes: snapshot.disk.freeBytes, volume: snapshot.disk.volume),
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func jobResponse(
        _ job: PlatformSetupJobState,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.PlatformSetupJobResponse {
        .init(
            job: self.job(job),
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func cancelResponse(
        _ job: PlatformSetupJobState?,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.PlatformSetupCancelResponse {
        .init(
            job: job.map(self.job),
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func entry(_ source: PlatformSetupEntry) -> Components.Schemas.PlatformSetupEntry {
        .init(
            platform: platform(source.platform),
            status: value(source.status.rawValue),
            reason: source.reason.map { value($0.rawValue) },
            toolchain: source.toolchain.map {
                .init(name: $0.name, version: $0.version, path: $0.path, minimumVersion: $0.minimumVersion)
            },
            system: source.system.map {
                .init(name: $0.name, version: $0.version, build: $0.build, installed: $0.installed)
            },
            device: source.device.map {
                .init(name: $0.name, modelId: $0.modelID, exists: $0.exists)
            },
            plan: source.plan.map(step),
            job: source.job.map(job),
            licenses: source.licenses.map { .init(id: $0.id, accepted: $0.accepted) },
            catalog: source.catalog.map(catalog),
            components: source.components.map {
                .init(id: $0.id, installed: $0.installed, version: $0.version, path: $0.path)
            }
        )
    }

    static func catalog(_ source: PlatformSetupCatalog) -> Components.Schemas.PlatformSetupCatalog {
        .init(
            models: source.models.map { .init(id: $0.id, name: $0.name) },
            systems: source.systems.map {
                .init(
                    version: $0.version,
                    build: $0.build,
                    installed: $0.installed,
                    downloadBytes: $0.downloadBytes,
                    unsupportedReason: $0.unsupportedReason.map { value($0.rawValue) },
                    modelIds: $0.modelIDs
                )
            }
        )
    }

    static func step(_ source: PlatformSetupStep) -> Components.Schemas.PlatformSetupStep {
        .init(
            kind: value(source.kind.rawValue),
            downloadBytes: source.downloadBytes,
            peakDiskBytes: source.peakDiskBytes,
            blockedBy: source.blockedBy.map(block),
            component: source.component
        )
    }

    static func block(_ source: PlatformSetupBlock) -> Components.Schemas.PlatformSetupBlock {
        switch source {
        case let .insufficientDisk(needBytes, freeBytes):
            .init(kind: value("insufficient_disk"), needBytes: needBytes, freeBytes: freeBytes)
        case let .toolchain(reason):
            .init(kind: value("toolchain"), reason: value(reason.rawValue))
        case let .deviceInUse(deviceID):
            .init(kind: value("device_in_use"), deviceId: deviceID)
        }
    }

    static func job(_ source: PlatformSetupJobState) -> Components.Schemas.PlatformSetupJob {
        var outcome: Components.Schemas.PlatformSetupOutcome?
        var failureClass: Components.Schemas.PlatformSetupFailureClass?
        switch source.outcome {
        case nil:
            break
        case .succeeded:
            outcome = value("succeeded") as Components.Schemas.PlatformSetupOutcome
        case .cancelled:
            outcome = value("cancelled") as Components.Schemas.PlatformSetupOutcome
        case let .failed(failure):
            outcome = value("failed") as Components.Schemas.PlatformSetupOutcome
            failureClass = value(failure.rawValue) as Components.Schemas.PlatformSetupFailureClass
        case .interrupted:
            outcome = value("interrupted") as Components.Schemas.PlatformSetupOutcome
        }
        return .init(
            id: source.id,
            platform: platform(source.platform),
            steps: source.steps.map { value($0.rawValue) },
            phase: value(source.phase.rawValue),
            outcome: outcome,
            failureClass: failureClass,
            bytesDone: source.bytesDone,
            bytesTotal: source.bytesTotal,
            bytesPerSecond: source.bytesPerSecond,
            consecutiveFailures: source.consecutiveFailures,
            startedAtMilliseconds: milliseconds(source.startedAt),
            updatedAtMilliseconds: milliseconds(source.updatedAt),
            stepIndex: source.stepIndex,
            resumable: source.resumable,
            bytesResumedFrom: source.bytesResumedFrom
        )
    }

    static func licenseResponse(
        id: String,
        text: String,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.PlatformSetupLicenseResponse {
        .init(
            id: id,
            text: text,
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }

    static func platform(_ source: DevicePlatform) -> Components.Schemas.DevicePlatform {
        switch source {
        case .iOS: .ios
        case .android: .android
        }
    }

    static func platform(_ source: Components.Schemas.DevicePlatform) -> DevicePlatform {
        switch source {
        case .ios: .iOS
        case .android: .android
        }
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// A generated string enum from the Swift raw value that the OpenAPI enum repeats. A raw
    /// value the contract lacks is a programming error caught by the round-trip test.
    private static func value<Wire: RawRepresentable>(_ raw: String) -> Wire where Wire.RawValue == String {
        guard let wire = Wire(rawValue: raw) else {
            preconditionFailure("openapi.yaml has no platform setup value '\(raw)' for \(Wire.self)")
        }
        return wire
    }
}
