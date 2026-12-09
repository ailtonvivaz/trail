import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

package extension AndroidToolsBacking {
    /// The port the app's own preferences name (`debug_http_host`, which Expo's dev launcher writes
    /// too), reversed when the app points at the device's loopback, and looked at alone. An app that
    /// names none uses React Native's default: on a phone `localhost:8081` (reversed), on an emulator
    /// the Mac through `10.0.2.2`, so there every JavaScript server listening on the Mac is a
    /// candidate, 8081 first. Preferences that cannot be read (release build, adb hiccup) are looked
    /// for at the default port on a phone, with no rule opened, and at every Mac server on an emulator.
    func reactNativeMetroCandidates(
        for context: ToolSessionContext,
        applicationID: String
    ) async throws -> [MetroEndpoint] {
        let instance = try await requireInstance(for: context)
        guard let adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "ADB is unavailable for this Android Tool operation.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "operation", value: "reactNative.metroCandidates"),
                ],
                causes: [.hostTransportUnavailable]
            )
        }
        let setting = await AndroidDevServerReverse.applicationDevServer(
            applicationID: applicationID,
            adbPath: adbExecutablePath,
            serial: instance.serial,
            executor: commandExecutor,
            user: await AndroidDeviceUser.resolve(
                adbPath: adbExecutablePath, serial: instance.serial, executor: commandExecutor
            )
        )
        let physical = namespace == .androidDevice
        guard let server = setting.devServer(physical: physical) else {
            // An emulator reaches every Mac port through `10.0.2.2`; a phone whose app could not be
            // read (release build, adb hiccup) is looked for at React Native's default port, with no
            // rule opened for it.
            return physical ? [MetroEndpoint(port: Int(AndroidDevServerReverse.defaultApplicationDevServer.port))]
                : HostMetroPorts.candidates()
        }
        await AndroidDevServerReverse.reverseIfMetro(
            server, adbPath: adbExecutablePath, serial: instance.serial, executor: commandExecutor
        )
        return [MetroEndpoint(port: Int(server.port))]
    }

    /// React Native reports `Build.MODEL` in Metro's device name; Trail's own name may be the AVD. A
    /// physical phone's target proves it runs here through the phone's logcat.
    func reactNativeDeviceIdentity(
        for context: ToolSessionContext,
        device: DeviceDescriptor
    ) async throws -> ReactNativeDeviceIdentity {
        let instance = try await requireInstance(for: context)
        let result = try await runObservabilityADB(
            ["-s", instance.serial, "shell", "getprop", "ro.product.model"],
            operation: "reactNative.deviceIdentity",
            deviceID: context.deviceID,
            outputLimitBytes: 4 * 1_024
        )
        let model = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        // Two phones of one model report the same name; an emulator's AVD is one per Mac.
        return ReactNativeDeviceIdentity(
            platform: .android,
            name: model.isEmpty ? device.name : model,
            requiresOwnershipProof: namespace == .androidDevice
        )
    }
}
