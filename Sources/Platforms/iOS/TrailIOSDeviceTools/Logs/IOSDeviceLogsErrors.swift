import TrailIOSDevice
import TrailRuntime

/// How a failure of the device's log tools is told to the caller: the one translation, `IOSDeviceFailureContainment`.
enum IOSDeviceLogsErrors {
    static func trailError(
        _ failure: IOSDeviceServiceFailure,
        operation: String,
        deviceID: DeviceID
    ) -> TrailError {
        IOSDeviceToolsLog.logs.debug(
            "device log operation failed",
            ["device": .id(deviceID.rawValue), "operation": .private(operation), "failure": .private(failure.message)]
        )
        return IOSDeviceFailureContainment.trailError(
            failure,
            kind: .read,
            deviceID: deviceID,
            unsupportedReason: .osVersionUnsupported
        )
    }

    /// Any error of a device log operation as a `TrailError`: cancellation, a `TrailError` and a service failure
    /// keep their meaning; the rest is a host failure.
    static func map(_ error: any Error, operation: String, deviceID: DeviceID) -> any Error {
        switch error {
        case is CancellationError:
            return error
        case let error as TrailError:
            return error
        case let failure as IOSDeviceServiceFailure:
            return trailError(failure, operation: operation, deviceID: deviceID)
        default:
            return trailError(.other(String(describing: type(of: error))), operation: operation, deviceID: deviceID)
        }
    }
}
