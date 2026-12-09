public protocol DeviceDiscoveryProvider: Sendable {
    var adapterID: String { get }
    /// Evidence-based toolchain presence. Defaults to `.configured`.
    func hostPlatformConfiguration() async -> HostPlatformConfiguration
    func discoverDevices() async throws -> [DeviceDescriptor]
}

public extension DeviceDiscoveryProvider {
    func hostPlatformConfiguration() async -> HostPlatformConfiguration {
        .configured
    }
}

/// A discovery provider that can say why a physical device it remembers is not reachable now (an iPhone's
/// Wi-Fi loss, a denied permission). The answer is the descriptor's own `device_disconnected` diagnostic
/// with a sentence and fields, so every client (CLI, MCP, Desktop) reads the same thing; `nil` when
/// it has nothing to add.
public protocol PhysicalDeviceDisconnectionExplaining: DeviceDiscoveryProvider {
    func disconnectionExplanation(for deviceID: DeviceID) -> SafeDiagnostic?
}

/// A discovery provider that sees physical devices passively on the network whose active probe
/// (e.g. an exclusive lockdown heartbeat) was deferred because another Trail on this Mac holds them.
public protocol PhysicalDeviceDeferredPresenceReporting: DeviceDiscoveryProvider {
    func deferredNetworkDeviceIDs() -> Set<DeviceID>
}

public struct DeviceDiscovery: Sendable {
    private struct ProviderOutcome: Sendable {
        let adapterID: String
        let devices: [DeviceDescriptor]
        let diagnostic: SafeDiagnostic?
        var notConfigured: HostPlatformSetup?
    }

    private let providers: [any DeviceDiscoveryProvider]

    public init(providers: [any DeviceDiscoveryProvider]) {
        self.providers = providers
    }

    public func discover() async -> DeviceDiscoverySnapshot {
        let outcomes = await withTaskGroup(
            of: ProviderOutcome.self,
            returning: [ProviderOutcome].self
        ) { group in
            for provider in providers {
                group.addTask {
                    if case let .notConfigured(setup) = await provider.hostPlatformConfiguration() {
                        return ProviderOutcome(
                            adapterID: provider.adapterID,
                            devices: [],
                            diagnostic: nil,
                            notConfigured: setup
                        )
                    }
                    do {
                        return ProviderOutcome(
                            adapterID: provider.adapterID,
                            devices: try await provider.discoverDevices(),
                            diagnostic: nil
                        )
                    } catch let error as TrailError {
                        return ProviderOutcome(
                            adapterID: provider.adapterID,
                            devices: [],
                            diagnostic: SafeDiagnostic(
                                code: "adapter_discovery_failed",
                                message: "A device adapter could not complete discovery.",
                                fields: [
                                    .init(key: "adapterId", value: provider.adapterID),
                                    .init(key: "cause", value: error.code.rawValue),
                                ]
                            )
                        )
                    } catch {
                        return ProviderOutcome(
                            adapterID: provider.adapterID,
                            devices: [],
                            diagnostic: SafeDiagnostic(
                                code: "adapter_discovery_failed",
                                message: "A device adapter could not complete discovery.",
                                fields: [
                                    .init(key: "adapterId", value: provider.adapterID),
                                    .init(key: "cause", value: "internal"),
                                ]
                            )
                        )
                    }
                }
            }

            var collected: [ProviderOutcome] = []
            for await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        return Self.merge(outcomes.sorted { $0.adapterID < $1.adapterID })
    }

    private static func merge(_ outcomes: [ProviderOutcome]) -> DeviceDiscoverySnapshot {
        var devicesByID: [DeviceID: DeviceDescriptor] = [:]
        var conflictedIDs: Set<DeviceID> = []
        var diagnostics: [SafeDiagnostic] = outcomes.compactMap(\.diagnostic)

        for outcome in outcomes {
            for candidate in outcome.devices.sorted(by: DeviceDescriptor.deterministicLessThan) {
                guard !conflictedIDs.contains(candidate.deviceID) else {
                    continue
                }
                guard let existing = devicesByID[candidate.deviceID] else {
                    devicesByID[candidate.deviceID] = candidate
                    continue
                }

                if existing.hasSameObservation(as: candidate) {
                    if candidate.observedMonotonicNanoseconds
                        > existing.observedMonotonicNanoseconds
                    {
                        devicesByID[candidate.deviceID] = candidate
                    }
                } else {
                    devicesByID.removeValue(forKey: candidate.deviceID)
                    conflictedIDs.insert(candidate.deviceID)
                    diagnostics.append(
                        SafeDiagnostic(
                            code: TrailErrorCode.deviceIdentityConflict.rawValue,
                            message: "Adapters reported incompatible data for one device ID.",
                            fields: [
                                .init(key: "deviceId", value: candidate.deviceID.rawValue),
                            ]
                        )
                    )
                }
            }
        }

        return DeviceDiscoverySnapshot(
            devices: devicesByID.values.sorted(by: DeviceDescriptor.deterministicLessThan),
            diagnostics: diagnostics.sorted(by: diagnosticLessThan),
            notConfigured: outcomes.compactMap(\.notConfigured),
            configurationRequired: !outcomes.isEmpty && outcomes.allSatisfy { $0.notConfigured != nil }
        )
    }

    private static func diagnosticLessThan(_ lhs: SafeDiagnostic, _ rhs: SafeDiagnostic) -> Bool {
        if lhs.code != rhs.code {
            return lhs.code < rhs.code
        }
        if lhs.message != rhs.message {
            return lhs.message < rhs.message
        }
        let lhsFields = lhs.fields.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{0}")
        let rhsFields = rhs.fields.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{0}")
        return lhsFields < rhsFields
    }
}
