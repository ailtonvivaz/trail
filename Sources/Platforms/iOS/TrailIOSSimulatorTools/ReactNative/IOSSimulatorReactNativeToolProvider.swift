import Foundation
import TrailIOSSimulator
import TrailLogging
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: ReactNativeToolProvider {
    /// The port the app's own preferences name (`ReactNativeAppleDevServer`), read from its data
    /// container on this Mac. A simulator shares the host's loopback, so that port on 127.0.0.1 is
    /// the app's Metro. Preferences that name none (an app on its built-in address) fall back to
    /// every JavaScript server listening on this Mac, 8081 first.
    public func reactNativeMetroCandidates(
        for context: ToolSessionContext,
        applicationID: String
    ) async throws -> [MetroEndpoint] {
        // The named port first; the Mac's live servers after it, because Expo's list of recently opened
        // dev servers is a history and its newest entry may be a Metro that is gone.
        let live = HostMetroPorts.candidates()
        guard let port = await applicationDevServerPort(applicationID, context: context) else { return live }
        return [MetroEndpoint(port: port)] + live.filter { $0.port != port }
    }

    /// React Native reports `UIDevice.name`, which on a simulator is the simulator's name.
    public func reactNativeDeviceIdentity(
        for context: ToolSessionContext,
        device: DeviceDescriptor
    ) async throws -> ReactNativeDeviceIdentity {
        ReactNativeDeviceIdentity(platform: .ios, name: device.name)
    }

    private func applicationDevServerPort(_ applicationID: String, context: ToolSessionContext) async -> Int? {
        do {
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: [
                        "simctl", "get_app_container", context.deviceID.nativeIdentifier, applicationID, "data",
                    ],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: max(1, policy.appDataContainerTimeoutNanoseconds)
            )
            let container = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.termination.succeeded, container.hasPrefix("/"), !container.contains("\n") else {
                IOSSimulatorReactNativeLog.native.debug(
                    "No data container for the React Native dev server app=\(applicationID, privacy: .private) stderr=\(result.standardError.prefix(200), privacy: .private)"
                )
                return nil
            }
            let preferences = URL(fileURLWithPath: container, isDirectory: true)
                .appendingPathComponent("Library/Preferences/\(applicationID).plist")
            guard FileManager.default.fileExists(atPath: preferences.path) else { return nil }
            return ReactNativeAppleDevServer.port(preferences: try Data(contentsOf: preferences))
        } catch is CancellationError {
            return nil
        } catch {
            IOSSimulatorReactNativeLog.native.debug(
                "React Native dev server not read app=\(applicationID, privacy: .private): \(error: error)"
            )
            return nil
        }
    }
}

enum IOSSimulatorReactNativeLog {
    static let native = TrailLogger(.ios, "react-native")
}
