import Foundation
import TrailRuntime

/// Pure conversion of `simctl list devices --json` output into Trail's canonical device model.
///
/// Process execution intentionally lives outside this type. Keeping `Data` and the monotonic
/// observation time injectable makes discovery deterministic and lets an adapter choose its own
/// cancellable process implementation.
public struct IOSSimulatorDiscoveryParser: Sendable {
    public init() {}

    public func parse(
        _ data: Data,
        observedMonotonicNanoseconds: UInt64
    ) throws -> [DeviceDescriptor] {
        let document: SimctlDocument
        do {
            document = try JSONDecoder().decode(SimctlDocument.self, from: data)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not decode the iOS Simulator device list.",
                retryable: true,
                details: [
                    .init(key: "source", value: "xcrun simctl list devices --json")
                ]
            )
        }

        var descriptors: [DeviceDescriptor] = []

        for runtimeIdentifier in document.devices.keys.sorted() {
            guard Self.isIOSRuntime(runtimeIdentifier),
                  let devices = document.devices[runtimeIdentifier]
            else {
                continue
            }

            for device in devices where device.isAvailable {
                guard let nativeIdentifier = Self.nonEmpty(device.udid) else {
                    continue
                }

                let observedState = Self.observedState(for: device.state)
                let deviceID = try DeviceID(
                    namespace: .iOSSimulator,
                    nativeIdentifier: nativeIdentifier
                )
                let name = Self.nonEmpty(device.name) ?? nativeIdentifier

                descriptors.append(
                    try DeviceDescriptor(
                        deviceID: deviceID,
                        platform: .iOS,
                        environment: .simulator,
                        name: name,
                        runtime: runtimeIdentifier,
                        hardwareModel: Self.nonEmpty(device.deviceTypeIdentifier),
                        observedState: observedState,
                        bootIdentity: Self.bootIdentity(
                            state: observedState,
                            lastBootedAt: device.lastBootedAt,
                            runtimeIdentifier: runtimeIdentifier
                        ),
                        observedMonotonicNanoseconds: observedMonotonicNanoseconds
                    )
                )
            }
        }

        return descriptors.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            return lhs.deviceID < rhs.deviceID
        }
    }

    private static func isIOSRuntime(_ identifier: String) -> Bool {
        identifier.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-")
    }

    /// `com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4` -> `27.2`.
    static func versionText(forRuntimeIdentifier identifier: String) -> String? {
        guard let range = identifier.range(of: "SimRuntime.iOS-") else { return nil }
        let parts = identifier[range.upperBound...].split(separator: "-").prefix { Int($0) != nil }
        return parts.isEmpty ? nil : parts.joined(separator: ".")
    }

    private static func observedState(for simctlState: String?) -> DeviceObservedState {
        switch simctlState?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "shutdown":
            .stopped
        case "booted":
            .started
        case "creating", "booting", "shutting down":
            .transitioning
        case "unavailable":
            .unavailable
        default:
            .unknown
        }
    }

    private static func bootIdentity(
        state: DeviceObservedState,
        lastBootedAt: String?,
        runtimeIdentifier: String
    ) -> String? {
        guard state == .started,
              let lastBootedAt = nonEmpty(lastBootedAt)
        else {
            return nil
        }

        // Length prefixes make the token unambiguous even if a future runtime identifier or
        // timestamp contains the separator. The source values remain inspectable in diagnostics.
        return "simctl-boot:\(runtimeIdentifier.utf8.count):\(runtimeIdentifier):\(lastBootedAt.utf8.count):\(lastBootedAt)"
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct SimctlDocument: Decodable, Sendable {
    let devices: [String: [SimctlDevice]]

    private enum CodingKeys: String, CodingKey {
        case devices
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        devices = try container.decodeIfPresent([String: [SimctlDevice]].self, forKey: .devices)
            ?? [:]
    }
}

private struct SimctlDevice: Decodable, Sendable {
    let udid: String?
    let name: String?
    let state: String?
    let isAvailableValue: Bool?
    let availability: String?
    let availabilityError: String?
    let lastBootedAt: String?
    /// The device type (`com.apple.CoreSimulator.SimDeviceType.iPhone-Duo`): its hardware model.
    let deviceTypeIdentifier: String?

    var isAvailable: Bool {
        if let isAvailableValue {
            return isAvailableValue
        }
        if let availabilityError,
           !availabilityError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return false
        }
        if let availability {
            return !availability.lowercased().contains("unavailable")
        }

        // Older simctl payloads omitted availability for usable devices. An explicit false or
        // availability error above still fails closed for unavailable devices.
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case udid
        case name
        case state
        case isAvailableValue = "isAvailable"
        case availability
        case availabilityError
        case lastBootedAt
        case deviceTypeIdentifier
    }
}

/// The commercial name of each Simulator device type (`simctl list -j devicetypes`): its `name`
/// ("iPhone 17 Pro") by its `identifier` (`com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro`).
/// The device type's name is the model's own name, also for a device type newer than this
/// macOS's device-model catalog.
public enum IOSSimulatorDeviceTypeNames {
    public static func parse(_ data: Data) throws -> [String: String] {
        let document = try JSONDecoder().decode(Document.self, from: data)
        var names: [String: String] = [:]
        for type in document.devicetypes {
            let name = type.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !type.identifier.isEmpty, !name.isEmpty else { continue }
            names[type.identifier] = name
        }
        return names
    }

    private struct Document: Decodable {
        let devicetypes: [DeviceType]
    }

    private struct DeviceType: Decodable {
        let identifier: String
        let name: String?
    }
}
