import TrailCoreAPI

/// A stub of the core client implements only the operation under test and
/// inherits an error for the others (the full client's stubs do the same with `APIProtocol`).
enum CoreAPIStubError: Error, CustomStringConvertible {
    case unimplemented(String)

    var description: String {
        switch self {
        case let .unimplemented(operation): "The core API stub does not implement \(operation)."
        }
    }
}

extension TrailCoreAPI.APIProtocol {
    func getHealth(
        _ input: Operations.GetHealth.Input
    ) async throws -> Operations.GetHealth.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("getHealth")
    }

    func getScreenInfo(
        _ input: Operations.GetScreenInfo.Input
    ) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("getScreenInfo")
    }

    func getDeviceFold(
        _ input: Operations.GetDeviceFold.Input
    ) async throws -> Operations.GetDeviceFold.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("getDeviceFold")
    }

    func changeDeviceFold(
        _ input: Operations.ChangeDeviceFold.Input
    ) async throws -> Operations.ChangeDeviceFold.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("changeDeviceFold")
    }

    func setDeviceRotationLock(
        _ input: Operations.SetDeviceRotationLock.Input
    ) async throws -> Operations.SetDeviceRotationLock.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("setDeviceRotationLock")
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("performInputAction")
    }

    func resolveDeviceFrame(
        _ input: Operations.ResolveDeviceFrame.Input
    ) async throws -> Operations.ResolveDeviceFrame.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("resolveDeviceFrame")
    }

    func readDeviceFrameAsset(
        _ input: Operations.ReadDeviceFrameAsset.Input
    ) async throws -> Operations.ReadDeviceFrameAsset.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("readDeviceFrameAsset")
    }

    func resolveDeviceModel(
        _ input: Operations.ResolveDeviceModel.Input
    ) async throws -> Operations.ResolveDeviceModel.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("resolveDeviceModel")
    }

    func readDeviceModelAsset(
        _ input: Operations.ReadDeviceModelAsset.Input
    ) async throws -> Operations.ReadDeviceModelAsset.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("readDeviceModelAsset")
    }

    func startDevice(
        _ input: Operations.StartDevice.Input
    ) async throws -> Operations.StartDevice.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("startDevice")
    }

    func stopDevice(
        _ input: Operations.StopDevice.Input
    ) async throws -> Operations.StopDevice.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("stopDevice")
    }

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("restartDevice")
    }

    func takeOverDevice(
        _ input: Operations.TakeOverDevice.Input
    ) async throws -> Operations.TakeOverDevice.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("takeOverDevice")
    }

    func useDevice(
        _ input: Operations.UseDevice.Input
    ) async throws -> Operations.UseDevice.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("useDevice")
    }

    func releaseDevice(
        _ input: Operations.ReleaseDevice.Input
    ) async throws -> Operations.ReleaseDevice.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("releaseDevice")
    }

    func useDeviceOverWifi(
        _ input: Operations.UseDeviceOverWifi.Input
    ) async throws -> Operations.UseDeviceOverWifi.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("useDeviceOverWifi")
    }

    func restartADBServer(
        _ input: Operations.RestartADBServer.Input
    ) async throws -> Operations.RestartADBServer.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("restartADBServer")
    }

    func submitRemotePairing(
        _ input: Operations.SubmitRemotePairing.Input
    ) async throws -> Operations.SubmitRemotePairing.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("submitRemotePairing")
    }

    func submitNearbyPairing(
        _ input: Operations.SubmitNearbyPairing.Input
    ) async throws -> Operations.SubmitNearbyPairing.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("submitNearbyPairing")
    }

    func revealNearbyPairing(
        _ input: Operations.RevealNearbyPairing.Input
    ) async throws -> Operations.RevealNearbyPairing.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("revealNearbyPairing")
    }

    func updateNearbyPairing(
        _ input: Operations.UpdateNearbyPairing.Input
    ) async throws -> Operations.UpdateNearbyPairing.Output {
        throw CoreAPIStubError.unimplemented("updateNearbyPairing")
    }

    func readRemotePairing(
        _ input: Operations.ReadRemotePairing.Input
    ) async throws -> Operations.ReadRemotePairing.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("readRemotePairing")
    }

    func renewRemoteClientCertificate(
        _ input: Operations.RenewRemoteClientCertificate.Input
    ) async throws -> Operations.RenewRemoteClientCertificate.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("renewRemoteClientCertificate")
    }

    func getDeviceControl(
        _ input: Operations.GetDeviceControl.Input
    ) async throws -> Operations.GetDeviceControl.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("getDeviceControl")
    }

    func releaseDeviceControl(
        _ input: Operations.ReleaseDeviceControl.Input
    ) async throws -> Operations.ReleaseDeviceControl.Output {
        _ = input
        throw CoreAPIStubError.unimplemented("releaseDeviceControl")
    }
}

/// A core client no operation of which may be reached: stands behind a full-wire test of an operation
/// outside the core slice.
struct UnusedCoreAPI: TrailCoreAPI.APIProtocol {}
