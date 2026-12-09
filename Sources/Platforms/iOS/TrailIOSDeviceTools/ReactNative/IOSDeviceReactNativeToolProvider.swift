import Foundation
import TrailIOSDevice
import TrailLogging
import TrailRuntime
import TrailTools

extension IOSDeviceToolsProvider: ReactNativeToolProvider {
    /// A Debug build of a React Native app on an iPhone reaches the Mac's Metro over the network;
    /// Trail reaches the same Metro on this Mac's loopback. The port is the one the app's own
    /// preferences name (`ReactNativeAppleDevServer`), pulled from its data container (a
    /// development-signed app lends it, like `devicectl device copy from`). Preferences that name
    /// none (an app on its built-in address) fall back to the Mac's live JavaScript servers.
    public func reactNativeMetroCandidates(
        for context: ToolSessionContext,
        applicationID: String
    ) async throws -> [MetroEndpoint] {
        try requireIOSDevice(context)
        // The named port first; the Mac's live servers after it, because Expo's list of recently opened
        // dev servers is a history and its newest entry may be a Metro that is gone.
        let live = HostMetroPorts.candidates()
        guard let port = await applicationDevServerPort(applicationID, context: context) else { return live }
        return [MetroEndpoint(port: port)] + live.filter { $0.port != port }
    }

    private func applicationDevServerPort(_ applicationID: String, context: ToolSessionContext) async -> Int? {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-rn-preferences-\(UUID().uuidString).plist")
        defer {
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
            } catch {
                IOSDeviceToolsLog.reactNative.debug(
                    "React Native preferences copy not removed: \(error: error)"
                )
            }
        }
        do {
            // Through `IOSDeviceToolCall`: the device refusing the container (a system app such as Settings, a
            // release build) left the borrow as a raw service failure, which the Session reads as a dead Runner
            // and retires itself (iPhone: Settings in front reopened the Session every few seconds).
            let deviceID = context.deviceID
            try await IOSDeviceToolCall.run(
                context.access,
                as: (any IOSDeviceCrashConnection).self,
                map: { error in
                    guard let failure = error as? IOSDeviceServiceFailure else { return error }
                    return IOSDeviceFailureContainment.trailError(failure, kind: .read, deviceID: deviceID)
                }
            ) { connection in
                _ = try await connection.deviceServices().pullFile(
                    domain: .appDataContainer(bundleIdentifier: applicationID),
                    path: "Library/Preferences/\(applicationID).plist",
                    to: destination
                )
            }
            return ReactNativeAppleDevServer.port(preferences: try Data(contentsOf: destination))
        } catch is CancellationError {
            return nil
        } catch {
            // A release build lends no container; an app never opened has no preferences yet.
            IOSDeviceToolsLog.reactNative.debug(
                "React Native dev server not read device=\(context.deviceID.rawValue, privacy: .id) app=\(applicationID, privacy: .private): \(error: error)"
            )
            return nil
        }
    }

    /// Since iOS 16 an app sees `UIDevice.name` as the generic model name ("iPhone") unless it has
    /// the user-assigned-name entitlement, so both names match. Two iPhones running the app on one
    /// Metro both report "iPhone": which target runs here is proven by this iPhone's log.
    public func reactNativeDeviceIdentity(
        for context: ToolSessionContext,
        device: DeviceDescriptor
    ) async throws -> ReactNativeDeviceIdentity {
        try requireIOSDevice(context)
        return ReactNativeDeviceIdentity(
            platform: .ios,
            name: device.name,
            alternativeNames: ReactNativeDeviceIdentity.appleGenericNames(hardwareModel: device.hardwareModel),
            requiresOwnershipProof: true
        )
    }
}
