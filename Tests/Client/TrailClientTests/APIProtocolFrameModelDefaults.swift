import TrailAPITypes
@testable import TrailClient

/// Existing narrow API stubs deliberately inherit a typed unavailable default. Production
/// `Client` supplies the generated endpoint implementation; this default keeps unrelated wire
/// tests honest without forcing every focused stub to pretend it can serve frame bytes.
extension APIProtocol {
    func resolveDeviceFrame(
        _ input: Operations.ResolveDeviceFrame.Input
    ) async throws -> Operations.ResolveDeviceFrame.Output {
        _ = input
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame output is unavailable."
        )
    }

    func diagnoseDeviceFrame(
        _ input: Operations.DiagnoseDeviceFrame.Input
    ) async throws -> Operations.DiagnoseDeviceFrame.Output {
        _ = input
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame diagnosis is unavailable."
        )
    }

    func repairDeviceFrame(
        _ input: Operations.RepairDeviceFrame.Input
    ) async throws -> Operations.RepairDeviceFrame.Output {
        _ = input
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame repair is unavailable."
        )
    }

    func readDeviceFrameAsset(
        _ input: Operations.ReadDeviceFrameAsset.Input
    ) async throws -> Operations.ReadDeviceFrameAsset.Output {
        _ = input
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame assets are unavailable."
        )
    }
}

/// Narrow API stubs inherit a typed unavailable default, like the frame operations.
extension APIProtocol {
    func resolveDeviceModel(
        _ input: Operations.ResolveDeviceModel.Input
    ) async throws -> Operations.ResolveDeviceModel.Output {
        _ = input
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device models are unavailable."
        )
    }

    func readDeviceModelAsset(
        _ input: Operations.ReadDeviceModelAsset.Input
    ) async throws -> Operations.ReadDeviceModelAsset.Output {
        _ = input
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device model assets are unavailable."
        )
    }
}
