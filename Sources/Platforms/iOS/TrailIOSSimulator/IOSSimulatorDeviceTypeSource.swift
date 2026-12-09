import Foundation
import TrailIOSDeviceFrame

private let deviceFrameCommandTimeoutNanoseconds: UInt64 = 10_000_000_000

/// The Simulator's device type, found through `simctl`: the device's `deviceTypeIdentifier`, then the
/// `.simdevicetype` bundle path CoreSimulator reports for that identifier.
struct IOSSimulatorDeviceTypeSource: IOSDeviceTypeSource {
    let deviceUDID: String
    let xcrunPath: String
    let commandExecutor: any SimulatorCommandExecuting

    func deviceType() async throws -> IOSDeviceTypeBundle? {
        guard let devicesData = try await simulatorFrameCommandJSON(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl", "list", "-j", "devices"],
                outputLimitBytes: 32 * 1_024 * 1_024
            ),
            label: "simctl devices",
            commandExecutor: commandExecutor
        ) else {
            return nil
        }
        let devices = try JSONDecoder().decode(SimctlDevicesDocument.self, from: devicesData)
        var resolvedDeviceTypeIdentifier: String?
        outer: for entries in devices.devices.values {
            if let match = entries.first(
                where: { $0.udid.caseInsensitiveCompare(deviceUDID) == .orderedSame }
            ) {
                resolvedDeviceTypeIdentifier = match.deviceTypeIdentifier
                break outer
            }
        }
        guard let deviceTypeIdentifier = resolvedDeviceTypeIdentifier,
              !deviceTypeIdentifier.isEmpty
        else {
            logUnavailable(reason: "simctl device type is unavailable")
            return nil
        }

        guard let typesData = try await simulatorFrameCommandJSON(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl", "list", "-j", "devicetypes"],
                outputLimitBytes: 32 * 1_024 * 1_024
            ),
            label: "simctl devicetypes",
            commandExecutor: commandExecutor
        ) else {
            return nil
        }
        let types = try JSONDecoder().decode(SimctlDeviceTypesDocument.self, from: typesData)
        let type = types.devicetypes.first { $0.identifier == deviceTypeIdentifier }
        guard let bundlePath = type?.bundlePath, bundlePath.hasPrefix("/") else {
            logUnavailable(reason: "simctl device type bundle is unavailable")
            return nil
        }
        return IOSDeviceTypeBundle(
            bundleURL: URL(fileURLWithPath: bundlePath, isDirectory: true).standardizedFileURL,
            productFamily: type?.productFamily
        )
    }

    private func logUnavailable(reason: String) {
        IOSSimulatorLog.runtime.debug(
            "iOS DeviceKit frame unavailable for \(deviceUDID, privacy: .id); reason=\(reason, privacy: .private)"
        )
    }
}

/// Reads a DeviceKit plist through `plutil`, as the Simulator always has.
struct IOSSimulatorPlistReader: IOSDeviceKitPlistReading {
    let commandExecutor: any SimulatorCommandExecuting

    func json(ofPlistAt url: URL, label: String) async throws -> Data? {
        try await simulatorFrameCommandJSON(
            SimulatorCommand(
                executable: "/usr/bin/plutil",
                arguments: ["-convert", "json", "-o", "-", url.path],
                outputLimitBytes: 1_024 * 1_024
            ),
            label: label,
            commandExecutor: commandExecutor
        )
    }
}

extension IOSDeviceFrameResolver {
    /// The Simulator's resolver: `simctl` names the device type, `plutil` reads its plists and the
    /// chrome's buttons stay pressable.
    init(
        deviceUDID: String,
        xcrunPath: String,
        commandExecutor: any SimulatorCommandExecuting,
        chromeRoot: URL = deviceKitChromeRoot,
        renderer: any IOSDeviceFrameRendering = CoreGraphicsIOSDeviceFrameRenderer()
    ) {
        self.init(
            deviceUDID: deviceUDID,
            deviceTypeSource: IOSSimulatorDeviceTypeSource(
                deviceUDID: deviceUDID,
                xcrunPath: xcrunPath,
                commandExecutor: commandExecutor
            ),
            plistReader: IOSSimulatorPlistReader(commandExecutor: commandExecutor),
            chromeRoot: chromeRoot,
            renderer: renderer
        )
    }
}

private func simulatorFrameCommandJSON(
    _ command: SimulatorCommand,
    label: String,
    commandExecutor: any SimulatorCommandExecuting
) async throws -> Data? {
    let result = try await commandExecutor.run(
        command,
        timeoutNanoseconds: deviceFrameCommandTimeoutNanoseconds
    )
    guard result.termination.succeeded else {
        IOSSimulatorLog.runtime.debug(
            "iOS DeviceKit \(label, privacy: .private) command exited unsuccessfully; stderr=\(result.standardError, privacy: .private)"
        )
        return nil
    }
    let data = Data(result.standardOutput.utf8)
    guard !data.isEmpty else {
        IOSSimulatorLog.runtime.debug(
            "iOS DeviceKit \(label, privacy: .private) command returned an empty JSON document"
        )
        return nil
    }
    return data
}

private struct SimctlDevicesDocument: Decodable, Sendable {
    let devices: [String: [SimctlDevice]]

    struct SimctlDevice: Decodable, Sendable {
        let udid: String
        let deviceTypeIdentifier: String?
    }
}

private struct SimctlDeviceTypesDocument: Decodable, Sendable {
    let devicetypes: [SimctlDeviceType]

    struct SimctlDeviceType: Decodable, Sendable {
        let identifier: String
        let bundlePath: String?
        let productFamily: String?
    }
}
