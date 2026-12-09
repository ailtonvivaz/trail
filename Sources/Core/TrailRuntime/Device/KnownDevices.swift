import Foundation

/// A physical device Trail remembers across runs: what the user sees in the list while the device
/// is unplugged. The platform keeps virtual devices, so only physical ones are recorded.
public struct KnownDevice: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let platform: DevicePlatform
    public let name: String
    public let runtime: String
    public let hardwareModel: String?
    /// The commercial model name (`DeviceDescriptor.modelName`) at the last sighting.
    public let modelName: String?
    /// The maker (`DeviceDescriptor.manufacturer`) at the last sighting; `nil` in a file written before it.
    public let manufacturer: String?
    public let firstSeenMilliseconds: Int64
    public let lastSeenMilliseconds: Int64
    public let lastTransport: DeviceTransport?
    /// Whether a Wi-Fi route was listed at the last sighting (`nil` in a file written before it).
    public let lastHadWirelessRoute: Bool?

    public init(
        deviceID: DeviceID,
        platform: DevicePlatform,
        name: String,
        runtime: String,
        hardwareModel: String? = nil,
        modelName: String? = nil,
        manufacturer: String? = nil,
        firstSeenMilliseconds: Int64,
        lastSeenMilliseconds: Int64,
        lastTransport: DeviceTransport? = nil,
        lastHadWirelessRoute: Bool? = nil
    ) {
        self.deviceID = deviceID
        self.platform = platform
        self.name = name
        self.runtime = runtime
        self.hardwareModel = hardwareModel
        self.modelName = modelName
        self.manufacturer = manufacturer
        self.firstSeenMilliseconds = firstSeenMilliseconds
        self.lastSeenMilliseconds = lastSeenMilliseconds
        self.lastTransport = lastTransport
        self.lastHadWirelessRoute = lastHadWirelessRoute
    }

    func withLastSeen(_ milliseconds: Int64) -> KnownDevice {
        KnownDevice(
            deviceID: deviceID,
            platform: platform,
            name: name,
            runtime: runtime,
            hardwareModel: hardwareModel,
            modelName: modelName,
            manufacturer: manufacturer,
            firstSeenMilliseconds: firstSeenMilliseconds,
            lastSeenMilliseconds: milliseconds,
            lastTransport: lastTransport,
            lastHadWirelessRoute: lastHadWirelessRoute
        )
    }

    /// The listing of the device while it is not reachable.
    /// `explanation` says why it is gone (a `device_disconnected` diagnostic with a sentence and fields);
    /// `nil` gives the plain one.
    func disconnectedDescriptor(
        observedMonotonicNanoseconds: UInt64,
        explanation: SafeDiagnostic? = nil
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: deviceID,
            platform: platform,
            environment: .physical,
            name: name,
            runtime: runtime,
            hardwareModel: hardwareModel,
            modelName: modelName,
            manufacturer: manufacturer,
            observedState: .unavailable,
            diagnostic: explanation ?? PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic(),
            presence: .disconnected,
            isKnown: true,
            lastSeenMilliseconds: lastSeenMilliseconds,
            lastTransport: lastTransport,
            lastHadWirelessRoute: lastHadWirelessRoute ?? false,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    /// The listing of a remembered device passively heard on Wi-Fi while another Trail holds its
    /// exclusive heartbeat: keeps the remembered metadata and marks it connected on `.network` so
    /// the catalog shows `inUseByOtherTrail` without opening a competing heartbeat.
    func deferredNetworkDescriptor(observedMonotonicNanoseconds: UInt64) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: deviceID,
            platform: platform,
            environment: .physical,
            name: name,
            runtime: runtime,
            hardwareModel: hardwareModel,
            modelName: modelName,
            manufacturer: manufacturer,
            observedState: .started,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.network],
                activeTransport: .network,
                hardwareModel: hardwareModel ?? "unknown",
                wirelessSetUp: true,
                networkAddress: nil
            ),
            presence: .connected,
            isKnown: true,
            lastSeenMilliseconds: lastSeenMilliseconds,
            lastTransport: .network,
            lastHadWirelessRoute: true,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }
}

/// Where the known physical devices live between runs. The daemon owns the file; the Runtime only
/// states the contract.
public protocol KnownDeviceStore: Sendable {
    /// What is stored; an unreadable store is empty (the implementation reports why).
    func load() async -> [KnownDevice]
    func save(_ devices: [KnownDevice]) async throws
}

/// A store that keeps nothing past the process. Tests and tools without a data directory.
public actor InMemoryKnownDeviceStore: KnownDeviceStore {
    private var devices: [KnownDevice]

    public init(_ devices: [KnownDevice] = []) {
        self.devices = devices
    }

    public func load() -> [KnownDevice] {
        devices
    }

    public func save(_ devices: [KnownDevice]) {
        self.devices = devices
    }
}

/// The union of what discovery sees now and what Trail remembers, as a pure function.
public enum KnownDeviceMerge {
    public struct Result: Sendable {
        public let snapshot: DeviceDiscoverySnapshot
        public let known: [KnownDevice]
        /// True only when the stored file must be written again.
        public let changed: Bool
    }

    /// How stale a stored `lastSeen` of a present device may get before the file is rewritten
    /// just to advance it.
    public static let defaultLastSeenWriteThrottleMilliseconds: Int64 = 10 * 60 * 1000

    /// - Parameters:
    ///   - present: what discovery found now.
    ///   - known: the stored records.
    ///   - previouslyPresent: the physical devices the previous merge found connected; one that
    ///     is gone now has its `lastSeen` recorded.
    ///   - lastSeenWriteThrottleMilliseconds: a present device's `lastSeen` is always `now` in the
    ///     result, but the file counts as changed for that alone only once the stored value is
    ///     older than this.
    public static func merge(
        present: DeviceDiscoverySnapshot,
        known: [KnownDevice],
        previouslyPresent: Set<DeviceID> = [],
        nowMilliseconds: Int64,
        lastSeenWriteThrottleMilliseconds: Int64 = defaultLastSeenWriteThrottleMilliseconds,
        disconnectionExplanations: [DeviceID: SafeDiagnostic] = [:],
        deferredNetworkDevices: Set<DeviceID> = []
    ) -> Result {
        var records = Dictionary(known.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, last in last })
        var changed = records.count != known.count
        var devices: [DeviceDescriptor] = []
        var presentPhysical: Set<DeviceID> = []

        for device in present.devices {
            guard device.environment == .physical else {
                devices.append(device)
                continue
            }
            presentPhysical.insert(device.deviceID)
            let existing = records[device.deviceID]
            let transport = device.physicalConnection?.activeTransport ?? existing?.lastTransport
            let hadWireless = device.physicalConnection.map { $0.transports.contains(.network) }
                ?? existing?.lastHadWirelessRoute
            let hardwareModel = device.hardwareModel ?? device.physicalConnection?.hardwareModel
                ?? existing?.hardwareModel
            let modelName = device.modelName ?? existing?.modelName
            let manufacturer = device.manufacturer ?? existing?.manufacturer
            // A device that does not trust this host (or cannot be read) is listed by its raw identifier:
            // the last name it gave stays, in the list and in the record, instead of the UDID.
            let name = device.name == device.deviceID.nativeIdentifier ? (existing?.name ?? device.name) : device.name
            let record = KnownDevice(
                deviceID: device.deviceID,
                platform: device.platform,
                name: name,
                runtime: device.runtime,
                hardwareModel: hardwareModel,
                modelName: modelName,
                manufacturer: manufacturer,
                firstSeenMilliseconds: existing?.firstSeenMilliseconds ?? nowMilliseconds,
                lastSeenMilliseconds: nowMilliseconds,
                lastTransport: transport,
                lastHadWirelessRoute: hadWireless
            )
            if let existing {
                let metadataUnchanged = existing.withLastSeen(nowMilliseconds) == record
                let stale = nowMilliseconds - existing.lastSeenMilliseconds >= lastSeenWriteThrottleMilliseconds
                records[device.deviceID] = record
                if !metadataUnchanged || stale { changed = true }
            } else {
                records[device.deviceID] = record
                changed = true
            }
            do {
                devices.append(
                    try DeviceDescriptor(
                        deviceID: device.deviceID,
                        platform: device.platform,
                        environment: .physical,
                        name: name,
                        runtime: device.runtime,
                        hardwareModel: device.hardwareModel,
                        modelName: modelName,
                        manufacturer: manufacturer,
                        observedState: device.observedState,
                        bootIdentity: device.bootIdentity,
                        sessionReadiness: device.sessionReadiness,
                        diagnostic: device.diagnostic,
                        physicalConnection: device.physicalConnection,
                        presence: .connected,
                        isKnown: true,
                        lastTransport: transport,
                        lastHadWirelessRoute: hadWireless ?? false,
                        observedMonotonicNanoseconds: device.observedMonotonicNanoseconds
                    )
                )
            } catch {
                // Built from a descriptor that already validated; keep the device as discovered.
                RuntimeLog.debug(
                    category: "known-devices",
                    "known_merge_present_rebuild_failed device=\(device.deviceID, privacy: .private) error=\((error as? TrailError)?.code.rawValue ?? "unknown", privacy: .private)"
                )
                devices.append(device)
            }
        }

        for deviceID in records.keys.sorted() where !presentPhysical.contains(deviceID) {
            guard var record = records[deviceID] else { continue }
            if deferredNetworkDevices.contains(deviceID) {
                do {
                    devices.append(try record.deferredNetworkDescriptor(observedMonotonicNanoseconds: 0))
                } catch {
                    RuntimeLog.debug(
                        category: "known-devices",
                        "known_merge_deferred_rejected device=\(deviceID, privacy: .private) error=\((error as? TrailError)?.code.rawValue ?? "unknown", privacy: .private)"
                    )
                }
                continue
            }
            if previouslyPresent.contains(deviceID) {
                // The last moment the device was seen is when it left.
                record = record.withLastSeen(nowMilliseconds)
                records[deviceID] = record
                changed = true
            }
            do {
                devices.append(try record.disconnectedDescriptor(
                    observedMonotonicNanoseconds: 0,
                    explanation: disconnectionExplanations[deviceID]
                ))
            } catch {
                // A record the descriptor rejects (empty name, namespace mismatch) stays in the
                // file but is not listed.
                RuntimeLog.debug(
                    category: "known-devices",
                    "known_merge_record_rejected device=\(deviceID, privacy: .private) error=\((error as? TrailError)?.code.rawValue ?? "unknown", privacy: .private)"
                )
            }
        }

        let snapshot = DeviceDiscoverySnapshot(
            devices: devices.sorted(by: DeviceDescriptor.deterministicLessThan),
            diagnostics: present.diagnostics,
            notConfigured: present.notConfigured,
            configurationRequired: present.configurationRequired
        )
        return Result(
            snapshot: snapshot,
            known: records.values.sorted { $0.deviceID < $1.deviceID },
            changed: changed
        )
    }
}
