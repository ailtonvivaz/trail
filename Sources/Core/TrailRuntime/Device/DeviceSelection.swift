public enum DeviceSelectionSource: String, Codable, Sendable {
    case commandOption
    case processEnvironment
    case soleStartedDevice
}

public struct DeviceSelection: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let source: DeviceSelectionSource

    public init(deviceID: DeviceID, source: DeviceSelectionSource) {
        self.deviceID = deviceID
        self.source = source
    }
}

/// Pure selection policy. Reading process arguments/environment remains a CLI responsibility.
public enum DeviceSelector {
    public static func select(
        commandOption: String?,
        processEnvironment: String?,
        from devices: [DeviceDescriptor],
        references: DeviceReferenceCatalog = DeviceReferenceCatalog()
    ) throws -> DeviceSelection {
        if let commandOption {
            let selected = try references.resolve(commandOption, from: devices)
            return DeviceSelection(deviceID: selected.deviceID, source: .commandOption)
        }
        if let processEnvironment {
            let selected = try references.resolve(processEnvironment, from: devices)
            return DeviceSelection(deviceID: selected.deviceID, source: .processEnvironment)
        }

        return try soleStartedDevice(in: devices)
    }

    public static func select(
        commandOption: DeviceID?,
        processEnvironment: DeviceID?,
        from devices: [DeviceDescriptor]
    ) throws -> DeviceSelection {
        if let commandOption {
            return DeviceSelection(deviceID: commandOption, source: .commandOption)
        }
        if let processEnvironment {
            return DeviceSelection(deviceID: processEnvironment, source: .processEnvironment)
        }

        return try soleStartedDevice(in: devices)
    }

    /// The only started device, the same rule for every selector form: none is a typed absence,
    /// several are an ambiguity that names them sorted.
    private static func soleStartedDevice(in devices: [DeviceDescriptor]) throws -> DeviceSelection {
        let candidates = devices
            .filter { $0.observedState == .started }
            .sorted(by: DeviceDescriptor.deterministicLessThan)

        guard !candidates.isEmpty else {
            throw TrailError(
                code: .deviceNotFound,
                message: "No started device is eligible; select a device explicitly.",
                details: [.init(key: "candidateCount", value: "0")]
            )
        }
        guard candidates.count == 1 else {
            throw TrailError(
                code: .deviceAmbiguous,
                message: "More than one started device is eligible; select one explicitly.",
                details: candidates.map {
                    TrailErrorDetail(key: "candidate", value: $0.deviceID.rawValue)
                }
            )
        }

        return DeviceSelection(deviceID: candidates[0].deviceID, source: .soleStartedDevice)
    }
}
