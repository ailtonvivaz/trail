import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The two rules every device-state change goes through: the person confirmed it, and what the
/// device had is written to the restore ledger BEFORE the change. A protocol so the providers' steps are tested
/// with a fake; production is `IOSDeviceSessionChangeGuard` over the Session's `DeviceSessionAccess`.
protocol IOSDeviceChangeGuarding: Sendable {
    /// Returns when the effect was confirmed (this call, or earlier in the Session for a `.session` scope); throws
    /// `confirmation_required` otherwise. Nothing has changed when it throws.
    func confirm(_ request: ConfirmationRequest) async throws
    /// Writes `original` under `key` before the change; the first original of a key is kept. A write error aborts
    /// the change.
    func recordRestore<Value: Encodable & Sendable>(_ key: DeviceRestoreKey, original: Value) async throws
    /// The provider undid the change itself: the ledger entry goes.
    func forgetRestore(_ key: DeviceRestoreKey) async throws
}

/// The Session's confirmation memory and restore ledger, for one lease.
struct IOSDeviceSessionChangeGuard: IOSDeviceChangeGuarding {
    let access: DeviceSessionAccess

    func confirm(_ request: ConfirmationRequest) async throws {
        try await access.requireConfirmation(request, confirmed: SessionCallConfirmation.isConfirmed)
    }

    func recordRestore<Value: Encodable & Sendable>(_ key: DeviceRestoreKey, original: Value) async throws {
        try await access.recordRestore(key, original: original, lifetime: .session)
    }

    func forgetRestore(_ key: DeviceRestoreKey) async throws {
        try await access.forgetRestore(key)
    }
}

/// How a failure of a device-state tool is told to the caller.
enum IOSDeviceStateToolsErrors {
    /// What a missing service means for the tool: the instruments hub exists only with a developer disk image
    /// mounted; the others are missing on an iOS that does not have them.
    enum MissingService {
        case developerDiskImage
        case osVersion

        var reason: PhysicalDeviceDiagnostic {
            switch self {
            case .developerDiskImage: .developerDiskImageMissing
            case .osVersion: .osVersionUnsupported
            }
        }
    }

    static func trailError(
        _ failure: IOSDeviceServiceFailure,
        capability: ToolCapabilityID,
        operation: String,
        missing: MissingService,
        deviceID: DeviceID,
        kind: IOSDeviceCallKind = .change
    ) -> TrailError {
        IOSDeviceToolsLog.state.debug(
            "device state operation failed",
            [
                "device": .id(deviceID.rawValue),
                "capability": .private(capability.rawValue),
                "operation": .private(operation),
                "failure": .private(failure.message),
            ]
        )
        return IOSDeviceFailureContainment.trailError(
            failure,
            kind: kind,
            deviceID: deviceID,
            unsupportedReason: missing.reason,
            details: [
                .init(key: "capability", value: capability.rawValue),
                .init(key: "operation", value: operation),
            ]
        )
    }

    /// Any error of a device-state operation as a `TrailError`: cancellation and a `TrailError` keep their meaning,
    /// a service failure is told by `IOSDeviceFailureContainment` (`kind`: a timeout on a change leaves its outcome unknown), the rest is a host failure.
    static func map(
        _ error: any Error,
        capability: ToolCapabilityID,
        operation: String,
        missing: MissingService,
        deviceID: DeviceID,
        kind: IOSDeviceCallKind = .change
    ) -> any Error {
        switch error {
        case is CancellationError:
            return error
        case let error as TrailError:
            return error
        case let failure as IOSDeviceServiceFailure:
            return trailError(
                failure, capability: capability, operation: operation, missing: missing, deviceID: deviceID, kind: kind
            )
        default:
            return trailError(
                .other(String(describing: type(of: error))),
                capability: capability,
                operation: operation,
                missing: missing,
                deviceID: deviceID,
                kind: kind
            )
        }
    }
}
