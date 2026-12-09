import TrailRuntime

/// What a device platform contributes to finding a React Native app's inspector: where Metro may
/// be reachable from that device, and how React Native names the device in Metro's list.
public protocol ReactNativeToolProvider: ToolProvider {
    /// Metro endpoints on the host where `applicationID` may find its dev server, most likely first.
    /// A platform that can read the app's own dev-server setting answers that one port only.
    func reactNativeMetroCandidates(
        for context: ToolSessionContext,
        applicationID: String
    ) async throws -> [MetroEndpoint]

    /// How React Native reports this device. `device` is what Trail knows about it.
    func reactNativeDeviceIdentity(
        for context: ToolSessionContext,
        device: DeviceDescriptor
    ) async throws -> ReactNativeDeviceIdentity
}

public enum ReactNativeDefaults {
    /// Metro's default port for both the React Native and the Expo CLIs.
    public static let metro = MetroEndpoint(port: 8081)
}

/// Looks for one app's React Native target across the device's Metro candidates.
public struct ReactNativeInspectorLocator: Sendable {
    public struct Located: Sendable {
        public let status: ReactNativeStatus
        /// The target to attach to, only when `status.state == .connected`.
        public let target: MetroTarget?

        public init(status: ReactNativeStatus, target: MetroTarget?) {
            self.status = status
            self.target = target
        }
    }

    private let client: MetroInspectorClient
    private let ownership: ReactNativeTargetOwnership

    /// One locator per daemon keeps what it proved about which device runs each app instance.
    public init(
        client: MetroInspectorClient = MetroInspectorClient(),
        ownership: ReactNativeTargetOwnership = ReactNativeTargetOwnership()
    ) {
        self.client = client
        self.ownership = ownership
    }

    /// `proof` is required when `identity.requiresOwnershipProof`; without it such a device's
    /// targets stay `ambiguousTarget`.
    public func locate(
        applicationID: String,
        identity: ReactNativeDeviceIdentity,
        candidates: [MetroEndpoint],
        proof: ReactNativeOwnershipProof? = nil
    ) async -> Located {
        var answered: MetroEndpoint?
        var unproven: MetroEndpoint?
        var unique: [MetroEndpoint] = []
        for candidate in candidates where !unique.contains(candidate) { unique.append(candidate) }
        for endpoint in unique {
            guard let targets = await client.targets(at: endpoint) else { continue }
            answered = answered ?? endpoint
            let matching = ReactNativeTargetMatcher.candidates(
                targets, applicationID: applicationID, identity: identity
            )
            guard !matching.isEmpty else { continue }
            guard identity.requiresOwnershipProof else {
                if matching.count == 1 { return Self.connected(matching[0], at: endpoint) }
                return Located(status: ReactNativeStatus(state: .ambiguousTarget, metro: endpoint), target: nil)
            }
            // A lone target that allows one debugger cannot be challenged (opening a session would
            // take it from React Native DevTools). On the only physical device of its platform it is
            // taken as before the challenge existed; any target that can prove itself must.
            if matching.count == 1, !identity.hasPhysicalPeers,
               !matching[0].capabilities.supportsMultipleDebuggers
            {
                return Self.connected(matching[0], at: endpoint)
            }
            guard let proof else {
                unproven = unproven ?? endpoint
                continue
            }
            switch await ownership.owner(among: matching, proof: proof, origin: endpoint.origin) {
            case let .owned(target):
                return Self.connected(target, at: endpoint)
            case .notHere:
                continue
            case .unproven:
                unproven = unproven ?? endpoint
            }
        }
        if let unproven {
            return Located(status: ReactNativeStatus(state: .ambiguousTarget, metro: unproven), target: nil)
        }
        return Located(
            status: ReactNativeStatus(state: answered == nil ? .noMetro : .targetNotFound, metro: answered),
            target: nil
        )
    }

    private static func connected(_ target: MetroTarget, at endpoint: MetroEndpoint) -> Located {
        let summary = ReactNativeStatusTarget(
            id: target.id, deviceName: target.deviceName,
            capabilities: target.capabilities, reactNativeVersion: nil
        )
        // A React Native that allows one debugger is read too: Trail shares one session per
        // app and steps aside when another debugger takes it.
        return Located(status: ReactNativeStatus(state: .connected, metro: endpoint, target: summary), target: target)
    }
}

public extension TrailToolbox {
    /// Finds the selected app's React Native inspector on this device over HTTP. A physical device's
    /// candidates prove which one runs here through a short debugger session each (only on targets
    /// that allow several debuggers) and this device's log, once per app instance.
    /// `otherDevices` are the other devices Trail knows on the same platform: a target reporting one
    /// of their names belongs to that device, never to this one.
    func locateReactNative(
        applicationID: String,
        device: DeviceDescriptor,
        otherDevices: [DeviceDescriptor] = [],
        using access: DeviceSessionAccess,
        locator: ReactNativeInspectorLocator = ReactNativeInspectorLocator()
    ) async throws -> ReactNativeInspectorLocator.Located {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let base = try provider(for: context)
        guard let reactNative = base as? any ReactNativeToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement React Native inspection.",
                details: [.init(key: "providerId", value: base.providerID)]
            )
        }
        let identity = try await reactNative.reactNativeDeviceIdentity(for: context, device: device)
            .excluding(otherDevices: otherDevices)
        let candidates = try await reactNative.reactNativeMetroCandidates(
            for: context, applicationID: applicationID
        )
        let proof = identity.requiresOwnershipProof
            ? ownershipProof(applicationID: applicationID, using: access)
            : nil
        return await locator.locate(
            applicationID: applicationID, identity: identity, candidates: candidates, proof: proof
        )
    }

    /// The app's own platform log on this device (`system` source: the JavaScript console is the
    /// very channel the marker must not go through).
    private func ownershipProof(applicationID: String, using access: DeviceSessionAccess) -> ReactNativeOwnershipProof {
        ReactNativeOwnershipProof(deviceID: access.deviceID) { [self] in
            let subscription = try await followLogsIncludingOwnershipMarkers(
                LogFollowRequest(scope: .application, applicationID: applicationID, source: .system),
                using: access
            )
            let messages = AsyncThrowingStream<String, any Error> { continuation in
                let pump = Task {
                    do {
                        for try await event in subscription.events {
                            if case let .entry(entry) = event { continuation.yield(entry.message) }
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in pump.cancel() }
            }
            return ReactNativeDeviceLog(messages: messages) { await subscription.close() }
        }
    }
}
