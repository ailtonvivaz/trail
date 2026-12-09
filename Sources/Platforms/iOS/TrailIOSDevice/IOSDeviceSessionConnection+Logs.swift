import Foundation

/// The device tools of this connection's generation (T1-b): the generation implements them over the Rust library
/// (`IDeviceGeneration`); a generation that does not (a test fake) answers `unsupported`.
extension IOSDeviceSessionConnection: IOSDeviceLogsConnection {
    public func selectedApplicationID() async -> String? {
        await sessionBinding.selectedApplicationID()
    }

    public func deviceServices() throws -> any IOSDeviceServices {
        guard let sharedReads else {
            throw IOSDeviceServiceFailure.unsupported("This physical device session has no device tools.")
        }
        return sharedReads
    }

    public func logServices() throws -> any IOSDeviceLogServices {
        guard let services = generation as? any IOSDeviceLogServices else {
            throw IOSDeviceServiceFailure.unsupported("This physical device session has no log tools.")
        }
        return services
    }
}
