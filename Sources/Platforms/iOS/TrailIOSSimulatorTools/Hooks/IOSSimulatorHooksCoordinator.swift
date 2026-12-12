import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

struct IOSSimulatorHooksPaths: Sendable {
    let directory: URL
    let networkConfig: URL
    let networkHandshake: URL
    let microphoneConfig: URL
    let cameraConfig: URL
    let cameraHandshake: URL
    let cameraCaptureState: URL

    init(configuration: IOSSimulatorConfiguration, nativeIdentifier: String) {
        let safe = nativeIdentifier.map {
            $0.isLetter || $0.isNumber || ".-_".contains($0) ? $0 : "_"
        }
        directory = configuration.dataDirectory
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("ios", isDirectory: true)
            .appendingPathComponent(String(safe), isDirectory: true)
        networkConfig = directory.appendingPathComponent("network.json")
        networkHandshake = directory.appendingPathComponent("network-handshake.json")
        microphoneConfig = directory.appendingPathComponent("microphone.json")
        cameraConfig = directory.appendingPathComponent("camera.json")
        cameraHandshake = directory.appendingPathComponent("camera-handshake.json")
        cameraCaptureState = directory.appendingPathComponent("camera-capture.json")
    }
}

/// Session generation that owns one shared-hooks domain on a Simulator.
///
/// Network, Camera and Microphone can coexist. A stale Session generation cannot replace or clear the
/// same domain owned by a newer generation.
struct HookOwnerIdentity: Sendable, Hashable {
    let sessionID: String
    let generation: UInt64

    init(sessionID: String, generation: UInt64) {
        self.sessionID = sessionID
        self.generation = generation
    }
}

public actor IOSSimulatorHooksCoordinator {
    public typealias DylibResolver = @Sendable () async throws -> URL?
    public typealias DylibAvailability = @Sendable () async -> Bool
    /// Whether the handshake's pid is a live process of this Simulator.
    public typealias ProcessLiveness = @Sendable (_ processID: Int, _ nativeIdentifier: String) -> Bool

    private enum HookDomain: String, Sendable, Hashable {
        case network
        case camera
        case microphone
    }

    private struct HookOwnerKey: Sendable, Hashable {
        let identity: HookOwnerIdentity
        let domain: HookDomain
    }

    private struct HookOwner: Sendable {
        let key: HookOwnerKey
        let applicationID: String
        let configPath: String
        let dylibPath: String
    }

    private struct RemoteState: Sendable {
        let dylibPath: String?
        let bundleIDs: String?
        let proxyConfigPath: String?
        let cameraConfigPath: String?
        let microphoneConfigPath: String?
    }

    private struct DeviceHookState: Sendable {
        let baseline: RemoteState
        var owners: [HookOwnerKey: HookOwner]
        var releasedOwners: [HookDomain: HookOwnerIdentity]
        var canonicalDylibPath: String?
    }

    private struct TransactionWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct NetworkConfig: Codable, Sendable {
        let enabled: Bool
        let host: String?
        let port: Int?
        let trafficID: String?
        let applicationID: String?
        let handshakePath: String?
        let sessionID: String?
        let generation: UInt64?

        enum CodingKeys: String, CodingKey {
            case enabled, host, port, handshakePath, generation
            case trafficID = "captureId"
            case applicationID = "applicationId"
            case sessionID = "sessionId"
        }
    }

    private struct CameraConfig: Codable, Sendable {
        let enabled: Bool
        let framePath: String?
        let handshakePath: String?
        let captureStatePath: String?
        let applicationID: String?
        let sessionID: String?
        let generation: UInt64?

        enum CodingKeys: String, CodingKey {
            case enabled, framePath, handshakePath, captureStatePath, generation
            case applicationID = "applicationId"
            case sessionID = "sessionId"
        }
    }

    private struct LocalSnapshot: Sendable {
        let networkConfig: Data?
        let networkHandshake: Data?
        let cameraConfig: Data?
        let microphoneConfig: Data?
        let cameraHandshake: Data?
        let cameraCaptureState: Data?
    }

    private struct NetworkHandshake: Decodable, Sendable {
        let bundleID: String
        let trafficID: String
        let processID: Int

        enum CodingKeys: String, CodingKey {
            case bundleID = "bundleId"
            case trafficID = "captureId"
            case processID = "pid"
        }
    }

    private struct CameraHandshake: Codable, Sendable {
        let bundleID: String
        let processID: Int
        let sessionID: String
        let generation: UInt64

        enum CodingKeys: String, CodingKey {
            case bundleID = "bundleId"
            case processID = "pid"
            case sessionID = "sessionId"
            case generation
        }
    }

    private struct CameraCaptureStateFile: Codable, Sendable {
        let bundleID: String
        let processID: Int
        let activeSessions: Int
        let hasCaptured: Bool

        enum CodingKeys: String, CodingKey {
            case bundleID = "bundleId"
            case processID = "pid"
            case activeSessions
            case hasCaptured
        }
    }

    private let configuration: IOSSimulatorConfiguration
    private let commandExecutor: any SimulatorCommandExecuting
    private let timeoutNanoseconds: UInt64
    private let resolveDylib: DylibResolver
    private let dylibAvailability: DylibAvailability?
    private let processIsAlive: ProcessLiveness

    /// Authoritative owners created by this coordinator. Environment variables are observation and
    /// compatibility baseline only; the presence of `TRAIL_CAMERA_CONFIG` is never ownership proof.
    private var devices: [String: DeviceHookState] = [:]
    private var transactions: Set<String> = []
    private var transactionWaiters: [String: [TransactionWaiter]] = [:]

    public init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        timeoutNanoseconds: UInt64 = 8_000_000_000,
        resolveDylib: DylibResolver? = nil,
        dylibAvailability: DylibAvailability? = nil,
        processIsAlive: @escaping ProcessLiveness = IOSSimulatorHostProcess.isAlive
    ) {
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.timeoutNanoseconds = timeoutNanoseconds
        self.dylibAvailability = dylibAvailability
        self.processIsAlive = processIsAlive
        self.resolveDylib = resolveDylib ?? {
            let environment = ProcessInfo.processInfo.environment
            if let explicit = environment["TRAIL_IOS_HOOKS_DYLIB"], !explicit.isEmpty {
                return URL(fileURLWithPath: explicit)
            }
            return nil
        }
    }

    /// Capability discovery: cheap when a builder answers (it builds on first use), else whether
    /// the resolver already has a library.
    func hookBinaryIsAvailable() async -> Bool {
        if let dylibAvailability { return await dylibAvailability() }
        do {
            return try await resolveDylib() != nil
        } catch {
            Self.logger.debug(
                "Could not resolve the iOS hooks binary during capability discovery",
                ["error.type": .type(of: error)]
            )
            return false
        }
    }

    // MARK: Network

    /// Compatibility entry point for the already shipped Network provider/tests.
    func activateNetwork(
        nativeIdentifier: String,
        host: String,
        port: Int,
        trafficID: String,
        applicationID: String,
        caCertificatePath: String?
    ) async throws -> NetworkActivation {
        try await activateNetwork(
            nativeIdentifier: nativeIdentifier,
            owner: HookOwnerIdentity(sessionID: "legacy-network", generation: 0),
            host: host,
            port: port,
            trafficID: trafficID,
            applicationID: applicationID,
            caCertificatePath: caCertificatePath
        )
    }

    func activateNetwork(
        nativeIdentifier: String,
        owner: HookOwnerIdentity,
        host: String,
        port: Int,
        trafficID: String,
        applicationID: String,
        caCertificatePath: String?
    ) async throws -> NetworkActivation {
        let paths = paths(for: nativeIdentifier)
        try await activate(
            domain: .network,
            nativeIdentifier: nativeIdentifier,
            owner: owner,
            applicationID: applicationID,
            configPath: paths.networkConfig.path
        ) { coordinator in
            try coordinator.removeIfPresent(paths.networkHandshake)
            try coordinator.write(
                NetworkConfig(
                    enabled: true,
                    host: host,
                    port: port,
                    trafficID: trafficID,
                    applicationID: applicationID,
                    handshakePath: paths.networkHandshake.path,
                    sessionID: owner.sessionID,
                    generation: owner.generation
                ),
                to: paths.networkConfig
            )
            if let caCertificatePath {
                try await coordinator.runSimctl([
                    "keychain", nativeIdentifier, "add-root-cert", caCertificatePath,
                ])
            }
        }

        return NetworkActivation(proxy: "\(host):\(port)", caInstalled: caCertificatePath != nil)
    }

    /// Compatibility clear preserves the exact command ordering while still reconciling
    /// the explicit owner registry. New providers should call the owner-scoped overload below.
    func deactivateNetwork(nativeIdentifier: String) async throws {
        try await beginTransaction(nativeIdentifier)
        defer { endTransaction(nativeIdentifier) }

        let paths = paths(for: nativeIdentifier)
        let localSnapshot = try localSnapshot(paths: paths)
        try prepareDirectory(paths)
        try write(disabledNetworkConfig, to: paths.networkConfig)
        try removeIfPresent(paths.networkHandshake)

        do {
            try await unsetenv("TRAIL_PROXY_CONFIG", nativeIdentifier: nativeIdentifier)
            let observed = try await remoteState(nativeIdentifier: nativeIdentifier)
            let current = RemoteState(
                dylibPath: observed.dylibPath,
                bundleIDs: observed.bundleIDs,
                proxyConfigPath: nil,
                cameraConfigPath: observed.cameraConfigPath,
                microphoneConfigPath: observed.microphoneConfigPath
            )
            var next = devices[nativeIdentifier]
                ?? recoveredState(from: observed, excluding: .network)
            next.owners = next.owners.filter { $0.key.domain != .network }
            try await applyLegacyNetworkClear(
                desiredState(for: next),
                replacing: current,
                nativeIdentifier: nativeIdentifier
            )
            try Task.checkCancellation()
            devices[nativeIdentifier] = next
        } catch {
            let localRollbackSucceeded = restore(localSnapshot, paths: paths)
            if !localRollbackSucceeded { devices.removeValue(forKey: nativeIdentifier) }
            throw error
        }
    }

    func deactivateNetwork(
        nativeIdentifier: String,
        owner: HookOwnerIdentity
    ) async throws {
        try await deactivate(
            domain: .network,
            nativeIdentifier: nativeIdentifier,
            owner: owner
        )
    }

    func probeNetwork(
        nativeIdentifier: String,
        trafficID: String,
        applicationID: String
    ) async throws -> NetworkProbe {
        try await probeNetworkOwned(
            nativeIdentifier: nativeIdentifier,
            owner: nil,
            trafficID: trafficID,
            applicationID: applicationID
        )
    }

    func probeNetwork(
        nativeIdentifier: String,
        owner: HookOwnerIdentity,
        trafficID: String,
        applicationID: String
    ) async throws -> NetworkProbe {
        try await probeNetworkOwned(
            nativeIdentifier: nativeIdentifier,
            owner: owner,
            trafficID: trafficID,
            applicationID: applicationID
        )
    }

    private func probeNetworkOwned(
        nativeIdentifier: String,
        owner: HookOwnerIdentity?,
        trafficID: String,
        applicationID: String
    ) async throws -> NetworkProbe {
        try await beginTransaction(nativeIdentifier)
        defer { endTransaction(nativeIdentifier) }
        if let owner {
            try requireOwner(
                owner,
                domain: .network,
                nativeIdentifier: nativeIdentifier
            )
        }

        let paths = paths(for: nativeIdentifier)
        do {
            let handshake = try JSONDecoder().decode(
                NetworkHandshake.self,
                from: Data(contentsOf: paths.networkHandshake)
            )
            guard handshake.bundleID == applicationID,
                  handshake.trafficID == trafficID,
                  handshake.processID > 0
            else {
                return NetworkProbe(verified: false, reason: "network-handshake-mismatch")
            }
            guard try await processIsRunning(
                handshake.processID,
                nativeIdentifier: nativeIdentifier
            ) else {
                return NetworkProbe(verified: false, reason: "network-process-not-running")
            }
            return NetworkProbe(
                verified: true,
                trafficID: trafficID,
                processID: handshake.processID
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            Self.logger.debug(
                "Network hook probe could not read or validate its handshake",
                [
                    "device": .private(nativeIdentifier),
                    "error.type": .type(of: error),
                ]
            )
            return NetworkProbe(verified: false, reason: "network-handshake-unavailable")
        }
    }

    // MARK: Camera

    func activateCamera(
        nativeIdentifier: String,
        owner: HookOwnerIdentity,
        applicationID: String,
        framePath: String
    ) async throws -> CameraHookActivation {
        let paths = paths(for: nativeIdentifier)
        try await activate(
            domain: .camera,
            nativeIdentifier: nativeIdentifier,
            owner: owner,
            applicationID: applicationID,
            configPath: paths.cameraConfig.path
        ) { coordinator in
            try coordinator.carryOverCameraHandshake(
                paths: paths,
                owner: owner,
                applicationID: applicationID,
                nativeIdentifier: nativeIdentifier
            )
            try coordinator.write(
                CameraConfig(
                    enabled: true,
                    framePath: framePath,
                    handshakePath: paths.cameraHandshake.path,
                    captureStatePath: paths.cameraCaptureState.path,
                    applicationID: applicationID,
                    sessionID: owner.sessionID,
                    generation: owner.generation
                ),
                to: paths.cameraConfig
            )
        }

        return CameraHookActivation(
            configPath: paths.cameraConfig.path,
            handshakePath: paths.cameraHandshake.path,
            requiresRelaunch: true
        )
    }

    /// A hook already loaded in a live process of the same app keeps proving itself: the hook
    /// writes its handshake once per process and re-reads `camera.json` on its own, so deleting
    /// the handshake on every (re)configuration (a new Session, a restarted daemon) would report a
    /// working hook as missing until the app is relaunched. The surviving handshake is re-issued
    /// for the new owner only when its pid is still a live process of this Simulator and the app
    /// is the same; any other handshake (another app, a dead process) is removed.
    private func carryOverCameraHandshake(
        paths: IOSSimulatorHooksPaths,
        owner: HookOwnerIdentity,
        applicationID: String,
        nativeIdentifier: String
    ) throws {
        var existing: CameraHandshake?
        if FileManager.default.fileExists(atPath: paths.cameraHandshake.path) {
            do {
                existing = try JSONDecoder().decode(
                    CameraHandshake.self,
                    from: Data(contentsOf: paths.cameraHandshake)
                )
            } catch {
                Self.logger.debug(
                    "Camera handshake could not be read before reconfiguration; removing it",
                    [
                        "device": .private(nativeIdentifier),
                        "error.type": .type(of: error),
                    ]
                )
            }
        }
        guard let existing,
              existing.bundleID == applicationID,
              existing.processID > 0,
              processIsAlive(existing.processID, nativeIdentifier)
        else {
            try removeIfPresent(paths.cameraHandshake)
            try removeIfPresent(paths.cameraCaptureState)
            return
        }
        try write(
            CameraHandshake(
                bundleID: existing.bundleID,
                processID: existing.processID,
                sessionID: owner.sessionID,
                generation: owner.generation
            ),
            to: paths.cameraHandshake
        )
        if let existingCapture = readCaptureStateFile(at: paths.cameraCaptureState, nativeIdentifier: nativeIdentifier),
           existingCapture.bundleID != applicationID || existingCapture.processID != existing.processID
        {
            try removeIfPresent(paths.cameraCaptureState)
        }
    }

    nonisolated func cameraHooksDirectory(for nativeIdentifier: String) -> URL {
        IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: nativeIdentifier
        ).directory
    }

    func deactivateCamera(
        nativeIdentifier: String,
        owner: HookOwnerIdentity
    ) async throws {
        try await deactivate(
            domain: .camera,
            nativeIdentifier: nativeIdentifier,
            owner: owner
        )
    }

    func probeCamera(
        nativeIdentifier: String,
        owner: HookOwnerIdentity,
        applicationID: String,
        expectedProcessID: Int? = nil
    ) async throws -> CameraHookProbe {
        try await beginTransaction(nativeIdentifier)
        defer { endTransaction(nativeIdentifier) }
        try requireOwner(owner, domain: .camera, nativeIdentifier: nativeIdentifier)

        let paths = paths(for: nativeIdentifier)
        do {
            let handshake = try JSONDecoder().decode(
                CameraHandshake.self,
                from: Data(contentsOf: paths.cameraHandshake)
            )
            guard handshake.bundleID == applicationID,
                  handshake.processID > 0,
                  handshake.sessionID == owner.sessionID,
                  handshake.generation == owner.generation,
                  expectedProcessID == nil || expectedProcessID == handshake.processID
            else {
                return CameraHookProbe(verified: false, reason: "camera-handshake-mismatch")
            }
            guard try await processIsRunning(
                handshake.processID,
                nativeIdentifier: nativeIdentifier
            ) else {
                return CameraHookProbe(verified: false, reason: "camera-process-not-running")
            }
            let captureState = resolveCaptureState(
                at: paths.cameraCaptureState,
                applicationID: applicationID,
                processID: handshake.processID,
                nativeIdentifier: nativeIdentifier
            )
            return CameraHookProbe(
                verified: true,
                processID: handshake.processID,
                captureState: captureState
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            Self.logger.debug(
                "Camera hook probe could not read or validate its handshake",
                [
                    "device": .private(nativeIdentifier),
                    "error.type": .type(of: error),
                ]
            )
            return CameraHookProbe(verified: false, reason: "camera-handshake-unavailable")
        }
    }

    // MARK: Microphone

    nonisolated func microphoneHooksDirectory(for nativeIdentifier: String) -> URL {
        IOSSimulatorHooksPaths(configuration: configuration, nativeIdentifier: nativeIdentifier).directory
    }

    func activateMicrophone(
        nativeIdentifier: String,
        owner: HookOwnerIdentity,
        applicationID: String,
        config: Data
    ) async throws {
        let paths = paths(for: nativeIdentifier)
        try await activate(
            domain: .microphone,
            nativeIdentifier: nativeIdentifier,
            owner: owner,
            applicationID: applicationID,
            configPath: paths.microphoneConfig.path
        ) { _ in
            try config.write(to: paths.microphoneConfig, options: .atomic)
        }
    }

    func deactivateMicrophone(
        nativeIdentifier: String,
        owner: HookOwnerIdentity
    ) async throws {
        try await deactivate(domain: .microphone, nativeIdentifier: nativeIdentifier, owner: owner)
    }

    // MARK: Transactions and ownership

    private func activate(
        domain: HookDomain,
        nativeIdentifier: String,
        owner: HookOwnerIdentity,
        applicationID: String,
        configPath: String,
        prepare: @Sendable (isolated IOSSimulatorHooksCoordinator) async throws -> Void
    ) async throws {
        try await beginTransaction(nativeIdentifier)
        defer { endTransaction(nativeIdentifier) }

        let paths = paths(for: nativeIdentifier)
        let previous = try await remoteState(nativeIdentifier: nativeIdentifier)
        let localSnapshot = try localSnapshot(paths: paths)
        let dylibURL = try await requireDylib(capability: domain.rawValue)
        var next = devices[nativeIdentifier] ?? DeviceHookState(
            baseline: previous,
            owners: [:],
            releasedOwners: [:],
            canonicalDylibPath: nil
        )
        try claim(
            owner,
            domain: domain,
            applicationID: applicationID,
            configPath: configPath,
            dylibPath: dylibURL.path,
            state: &next,
            nativeIdentifier: nativeIdentifier
        )

        do {
            try prepareDirectory(paths)
            try await prepare(self)
            try await apply(
                desiredState(for: next),
                replacing: previous,
                nativeIdentifier: nativeIdentifier
            )
            try Task.checkCancellation()
            devices[nativeIdentifier] = next
        } catch {
            let localRollbackSucceeded = restore(localSnapshot, paths: paths)
            let rollbackSucceeded = await restoreUncancelled(
                previous,
                nativeIdentifier: nativeIdentifier,
                operation: "\(domain.rawValue) activation"
            )
            if !localRollbackSucceeded || !rollbackSucceeded {
                devices.removeValue(forKey: nativeIdentifier)
            }
            throw error
        }
    }

    private func beginTransaction(_ nativeIdentifier: String) async throws {
        while transactions.contains(nativeIdentifier) {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume()
                        return
                    }
                    transactionWaiters[nativeIdentifier, default: []].append(
                        TransactionWaiter(id: waiterID, continuation: continuation)
                    )
                }
                try Task.checkCancellation()
            } onCancel: {
                Task {
                    await self.cancelTransactionWaiter(
                        waiterID,
                        nativeIdentifier: nativeIdentifier
                    )
                }
            }
        }
        try Task.checkCancellation()
        transactions.insert(nativeIdentifier)
    }

    private func endTransaction(_ nativeIdentifier: String) {
        transactions.remove(nativeIdentifier)
        let waiters = transactionWaiters.removeValue(forKey: nativeIdentifier) ?? []
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func cancelTransactionWaiter(
        _ waiterID: UUID,
        nativeIdentifier: String
    ) {
        guard var waiters = transactionWaiters[nativeIdentifier],
              let index = waiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            transactionWaiters.removeValue(forKey: nativeIdentifier)
        } else {
            transactionWaiters[nativeIdentifier] = waiters
        }
        waiter.continuation.resume()
    }

    private func claim(
        _ identity: HookOwnerIdentity,
        domain: HookDomain,
        applicationID: String,
        configPath: String,
        dylibPath: String,
        state: inout DeviceHookState,
        nativeIdentifier: String
    ) throws {
        if !state.owners.isEmpty,
           let canonical = state.canonicalDylibPath,
           canonical != dylibPath
        {
            throw TrailError(
                code: .claimConflict,
                message: "All iOS hooks must use the same immutable binary.",
                details: [
                    .init(key: "device", value: nativeIdentifier),
                    .init(key: "domain", value: domain.rawValue),
                    .init(key: "expectedDylib", value: canonical),
                    .init(key: "actualDylib", value: dylibPath),
                ]
            )
        }
        if let existing = state.owners.first(where: { $0.key.domain == domain })?.value,
           existing.key.identity != identity
        {
            guard identity.generation > existing.key.identity.generation else {
                throw TrailError(
                    code: identity.generation < existing.key.identity.generation
                        ? .sessionStale
                        : .claimConflict,
                    message: "The iOS hook domain belongs to another Session generation.",
                    details: [
                        .init(key: "device", value: nativeIdentifier),
                        .init(key: "domain", value: domain.rawValue),
                        .init(key: "sessionId", value: existing.key.identity.sessionID),
                        .init(key: "generation", value: String(existing.key.identity.generation)),
                    ]
                )
            }
            state.owners = state.owners.filter { $0.key.domain != domain }
        }

        let key = HookOwnerKey(identity: identity, domain: domain)
        state.canonicalDylibPath = dylibPath
        state.releasedOwners.removeValue(forKey: domain)
        state.owners[key] = HookOwner(
            key: key,
            applicationID: applicationID,
            configPath: configPath,
            dylibPath: dylibPath
        )
    }

    private func requireOwner(
        _ identity: HookOwnerIdentity,
        domain: HookDomain,
        nativeIdentifier: String
    ) throws {
        guard let state = devices[nativeIdentifier],
              let existing = state.owners.first(where: { $0.key.domain == domain })?.value
        else {
            throw TrailError(
                code: .sessionStale,
                message: "The iOS hook domain has no owner in this coordinator generation.",
                details: [
                    .init(key: "device", value: nativeIdentifier),
                    .init(key: "domain", value: domain.rawValue),
                ]
            )
        }
        guard existing.key.identity == identity else {
            throw staleOwnerError(
                existing: existing,
                domain: domain,
                nativeIdentifier: nativeIdentifier
            )
        }
    }

    private func staleOwnerError(
        existing: HookOwner,
        domain: HookDomain,
        nativeIdentifier: String
    ) -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "The iOS hook operation belongs to a stale Session generation.",
            details: [
                .init(key: "device", value: nativeIdentifier),
                .init(key: "domain", value: domain.rawValue),
                .init(key: "sessionId", value: existing.key.identity.sessionID),
                .init(key: "generation", value: String(existing.key.identity.generation)),
            ]
        )
    }

    private func deactivate(
        domain: HookDomain,
        nativeIdentifier: String,
        owner: HookOwnerIdentity
    ) async throws {
        try await beginTransaction(nativeIdentifier)
        defer { endTransaction(nativeIdentifier) }

        guard var next = devices[nativeIdentifier] else {
            throw TrailError(
                code: .sessionStale,
                message: "The iOS hook domain has no owner in this coordinator generation.",
                details: [
                    .init(key: "device", value: nativeIdentifier),
                    .init(key: "domain", value: domain.rawValue),
                ]
            )
        }
        guard let existing = next.owners.first(where: { $0.key.domain == domain })?.value else {
            if next.releasedOwners[domain] == owner { return }
            throw TrailError(
                code: .sessionStale,
                message: "The iOS hook domain is not owned by this Session generation.",
                details: [
                    .init(key: "device", value: nativeIdentifier),
                    .init(key: "domain", value: domain.rawValue),
                ]
            )
        }
        guard existing.key.identity == owner else {
            throw staleOwnerError(
                existing: existing,
                domain: domain,
                nativeIdentifier: nativeIdentifier
            )
        }
        next.owners.removeValue(forKey: existing.key)
        next.releasedOwners[domain] = owner
        if next.owners.isEmpty { next.canonicalDylibPath = nil }

        let paths = paths(for: nativeIdentifier)
        let previous = try await remoteState(nativeIdentifier: nativeIdentifier)
        let localSnapshot = try localSnapshot(paths: paths)

        do {
            try prepareDirectory(paths)
            switch domain {
            case .network:
                try write(disabledNetworkConfig, to: paths.networkConfig)
                try removeIfPresent(paths.networkHandshake)
            case .camera:
                try write(disabledCameraConfig, to: paths.cameraConfig)
                try removeIfPresent(paths.cameraHandshake)
                try removeIfPresent(paths.cameraCaptureState)
            case .microphone:
                try removeIfPresent(paths.microphoneConfig)
            }
            try await apply(
                desiredState(for: next),
                replacing: previous,
                nativeIdentifier: nativeIdentifier
            )
            try Task.checkCancellation()
            devices[nativeIdentifier] = next
        } catch {
            let localRollbackSucceeded = restore(localSnapshot, paths: paths)
            let rollbackSucceeded = await restoreUncancelled(
                previous,
                nativeIdentifier: nativeIdentifier,
                operation: "\(domain.rawValue) deactivation"
            )
            if !localRollbackSucceeded || !rollbackSucceeded {
                devices.removeValue(forKey: nativeIdentifier)
            }
            throw error
        }
    }

    private func recoveredState(
        from remote: RemoteState,
        excluding domain: HookDomain
    ) -> DeviceHookState {
        let proxy = domain == .network ? nil : remote.proxyConfigPath
        let camera = domain == .camera ? nil : remote.cameraConfigPath
        let microphone = domain == .microphone ? nil : remote.microphoneConfigPath
        let otherDomainHasConfiguration = proxy != nil || camera != nil || microphone != nil
        let baseline = RemoteState(
            dylibPath: otherDomainHasConfiguration ? remote.dylibPath : nil,
            bundleIDs: otherDomainHasConfiguration ? remote.bundleIDs : nil,
            proxyConfigPath: proxy,
            cameraConfigPath: camera,
            microphoneConfigPath: microphone
        )
        return DeviceHookState(
            baseline: baseline,
            owners: [:],
            releasedOwners: [:],
            canonicalDylibPath: nil
        )
    }

    private func desiredState(for state: DeviceHookState) -> RemoteState {
        let network = state.owners.first { $0.key.domain == .network }?.value
        let camera = state.owners.first { $0.key.domain == .camera }?.value
        let microphone = state.owners.first { $0.key.domain == .microphone }?.value
        var bundles = Self.bundleIDSet(state.baseline.bundleIDs)
        for owner in state.owners.values {
            bundles.insert(owner.applicationID)
        }
        let dylib = state.owners.isEmpty
            ? state.baseline.dylibPath
            : state.canonicalDylibPath
        return RemoteState(
            dylibPath: dylib,
            bundleIDs: bundles.isEmpty ? nil : bundles.sorted().joined(separator: ","),
            proxyConfigPath: network?.configPath ?? state.baseline.proxyConfigPath,
            cameraConfigPath: camera?.configPath ?? state.baseline.cameraConfigPath,
            microphoneConfigPath: microphone?.configPath ?? state.baseline.microphoneConfigPath
        )
    }

    // MARK: Environment and files

    private var disabledNetworkConfig: NetworkConfig {
        NetworkConfig(
            enabled: false,
            host: nil,
            port: nil,
            trafficID: nil,
            applicationID: nil,
            handshakePath: nil,
            sessionID: nil,
            generation: nil
        )
    }

    private var disabledCameraConfig: CameraConfig {
        CameraConfig(
            enabled: false,
            framePath: nil,
            handshakePath: nil,
            captureStatePath: nil,
            applicationID: nil,
            sessionID: nil,
            generation: nil
        )
    }

    private func resolveCaptureState(
        at url: URL,
        applicationID: String,
        processID: Int,
        nativeIdentifier: String
    ) -> CameraAppCaptureState {
        guard let file = readCaptureStateFile(at: url, nativeIdentifier: nativeIdentifier),
              file.bundleID == applicationID,
              file.processID == processID
        else {
            return .waiting
        }
        if file.activeSessions > 0 { return .streaming }
        return file.hasCaptured ? .closed : .waiting
    }

    private func readCaptureStateFile(
        at url: URL,
        nativeIdentifier: String
    ) -> CameraCaptureStateFile? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(CameraCaptureStateFile.self, from: data)
        } catch {
            Self.logger.debug(
                "Camera capture state file could not be read",
                [
                    "device": .private(nativeIdentifier),
                    "error.type": .type(of: error),
                ]
            )
            return nil
        }
    }

    private func paths(for nativeIdentifier: String) -> IOSSimulatorHooksPaths {
        IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: nativeIdentifier
        )
    }

    private func prepareDirectory(_ paths: IOSSimulatorHooksPaths) throws {
        try FileManager.default.createDirectory(
            at: paths.directory,
            withIntermediateDirectories: true
        )
    }

    private func localSnapshot(paths: IOSSimulatorHooksPaths) throws -> LocalSnapshot {
        LocalSnapshot(
            networkConfig: try readIfPresent(paths.networkConfig),
            networkHandshake: try readIfPresent(paths.networkHandshake),
            cameraConfig: try readIfPresent(paths.cameraConfig),
            microphoneConfig: try readIfPresent(paths.microphoneConfig),
            cameraHandshake: try readIfPresent(paths.cameraHandshake),
            cameraCaptureState: try readIfPresent(paths.cameraCaptureState)
        )
    }

    private func requireDylib(capability: String) async throws -> URL {
        guard let dylibURL = try await resolveDylib() else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS hooks dylib is unavailable.",
                details: [.init(key: "capability", value: capability)]
            )
        }
        return dylibURL
    }

    private func remoteState(nativeIdentifier: String) async throws -> RemoteState {
        let dylib = try await getenv("DYLD_INSERT_LIBRARIES", nativeIdentifier: nativeIdentifier)
        let bundles = try await getenv("TRAIL_HOOKS_BUNDLE_IDS", nativeIdentifier: nativeIdentifier)
        let proxy = try await getenv("TRAIL_PROXY_CONFIG", nativeIdentifier: nativeIdentifier)
        let camera = try await getenv("TRAIL_CAMERA_CONFIG", nativeIdentifier: nativeIdentifier)
        let microphone = try await getenv("TRAIL_MICROPHONE_CONFIG", nativeIdentifier: nativeIdentifier)
        return RemoteState(
            dylibPath: dylib,
            bundleIDs: bundles,
            proxyConfigPath: proxy,
            cameraConfigPath: camera,
            microphoneConfigPath: microphone
        )
    }

    private func apply(
        _ desired: RemoteState,
        replacing current: RemoteState,
        nativeIdentifier: String
    ) async throws {
        let ordered: [(String, String?, String?)] = [
            ("TRAIL_HOOKS_BUNDLE_IDS", current.bundleIDs, desired.bundleIDs),
            ("TRAIL_PROXY_CONFIG", current.proxyConfigPath, desired.proxyConfigPath),
            ("TRAIL_CAMERA_CONFIG", current.cameraConfigPath, desired.cameraConfigPath),
            ("TRAIL_MICROPHONE_CONFIG", current.microphoneConfigPath, desired.microphoneConfigPath),
            ("DYLD_INSERT_LIBRARIES", current.dylibPath, desired.dylibPath),
        ]
        for (name, oldValue, newValue) in ordered where oldValue != newValue {
            try Task.checkCancellation()
            if let newValue {
                try await setenv(name, newValue, nativeIdentifier: nativeIdentifier)
            } else {
                try await unsetenv(name, nativeIdentifier: nativeIdentifier)
            }
        }
    }

    /// The compatibility Network clear removes the dylib before its allowlist. Keep
    /// that order for existing callers while all new owner-scoped operations use the
    /// canonical full-state ordering above.
    private func applyLegacyNetworkClear(
        _ desired: RemoteState,
        replacing current: RemoteState,
        nativeIdentifier: String
    ) async throws {
        let ordered: [(String, String?, String?)] = [
            ("TRAIL_CAMERA_CONFIG", current.cameraConfigPath, desired.cameraConfigPath),
            ("TRAIL_MICROPHONE_CONFIG", current.microphoneConfigPath, desired.microphoneConfigPath),
            ("DYLD_INSERT_LIBRARIES", current.dylibPath, desired.dylibPath),
            ("TRAIL_HOOKS_BUNDLE_IDS", current.bundleIDs, desired.bundleIDs),
        ]
        for (name, oldValue, newValue) in ordered where oldValue != newValue {
            try Task.checkCancellation()
            if let newValue {
                try await setenv(name, newValue, nativeIdentifier: nativeIdentifier)
            } else {
                try await unsetenv(name, nativeIdentifier: nativeIdentifier)
            }
        }
    }

    private func restoreUncancelled(
        _ state: RemoteState,
        nativeIdentifier: String,
        operation: String
    ) async -> Bool {
        let restored = await Task {
            await self.restore(state, nativeIdentifier: nativeIdentifier)
        }.value
        guard !restored else { return true }
        Self.logger.debug(
            "iOS hook rollback completed with environment restoration failures",
            [
                "device": .private(nativeIdentifier),
                "operation": .private(operation),
            ]
        )
        return false
    }

    private func restore(_ state: RemoteState, nativeIdentifier: String) async -> Bool {
        var restored = true
        for (name, value) in [
            ("TRAIL_HOOKS_BUNDLE_IDS", state.bundleIDs),
            ("TRAIL_PROXY_CONFIG", state.proxyConfigPath),
            ("TRAIL_CAMERA_CONFIG", state.cameraConfigPath),
            ("TRAIL_MICROPHONE_CONFIG", state.microphoneConfigPath),
            ("DYLD_INSERT_LIBRARIES", state.dylibPath),
        ] {
            do {
                if let value {
                    try await setenv(name, value, nativeIdentifier: nativeIdentifier)
                } else {
                    try await unsetenv(name, nativeIdentifier: nativeIdentifier)
                }
            } catch {
                restored = false
                Self.logger.debug(
                    "Failed to restore iOS hook environment after mutation failure",
                    ["variable": .private(name), "error.type": .type(of: error)]
                )
            }
        }
        return restored
    }

    private func getenv(_ name: String, nativeIdentifier: String) async throws -> String? {
        let result = try await commandExecutor.run(
            launchctlCommand(["getenv", name], nativeIdentifier: nativeIdentifier),
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else { return nil }
        let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func setenv(_ name: String, _ value: String, nativeIdentifier: String) async throws {
        try await runLaunchctl(["setenv", name, value], nativeIdentifier: nativeIdentifier)
    }

    private func unsetenv(_ name: String, nativeIdentifier: String) async throws {
        try await runLaunchctl(["unsetenv", name], nativeIdentifier: nativeIdentifier)
    }

    private func runLaunchctl(_ arguments: [String], nativeIdentifier: String) async throws {
        try await requireSuccess(
            launchctlCommand(arguments, nativeIdentifier: nativeIdentifier),
            nativeIdentifier: nativeIdentifier
        )
    }

    private func runSimctl(_ arguments: [String]) async throws {
        let nativeIdentifier = arguments.dropFirst().first ?? "unknown"
        try await requireSuccess(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: ["simctl"] + arguments,
                outputLimitBytes: 64 * 1_024
            ),
            nativeIdentifier: nativeIdentifier
        )
    }

    private func processIsRunning(
        _ processID: Int,
        nativeIdentifier: String
    ) async throws -> Bool {
        processIsAlive(processID, nativeIdentifier)
    }

    private func requireSuccess(
        _ command: SimulatorCommand,
        nativeIdentifier: String
    ) async throws {
        let result = try await commandExecutor.run(command, timeoutNanoseconds: timeoutNanoseconds)
        guard result.termination.succeeded else {
            Self.logger.debug(
                "iOS hook command failed",
                [
                    "device": .private(nativeIdentifier),
                    "termination": .private(result.termination),
                ]
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator hook environment mutation failed.",
                retryable: true,
                details: [.init(key: "device", value: nativeIdentifier)]
            )
        }
    }

    private func launchctlCommand(
        _ arguments: [String],
        nativeIdentifier: String
    ) -> SimulatorCommand {
        SimulatorCommand(
            executable: configuration.xcrunPath,
            arguments: ["simctl", "spawn", nativeIdentifier, "launchctl"] + arguments,
            outputLimitBytes: 64 * 1_024
        )
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Idempotent cleanup.
        }
    }

    private func restore(_ snapshot: LocalSnapshot, paths: IOSSimulatorHooksPaths) -> Bool {
        let results = [
            restore(snapshot.networkConfig, to: paths.networkConfig, label: "network config"),
            restore(
                snapshot.networkHandshake,
                to: paths.networkHandshake,
                label: "network handshake"
            ),
            restore(snapshot.cameraConfig, to: paths.cameraConfig, label: "camera config"),
            restore(snapshot.microphoneConfig, to: paths.microphoneConfig, label: "microphone config"),
            restore(
                snapshot.cameraHandshake,
                to: paths.cameraHandshake,
                label: "camera handshake"
            ),
            restore(
                snapshot.cameraCaptureState,
                to: paths.cameraCaptureState,
                label: "camera capture state"
            ),
        ]
        return results.allSatisfy { $0 }
    }

    private func restore(_ data: Data?, to url: URL, label: String) -> Bool {
        do {
            if let data {
                try data.write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return true
        } catch {
            Self.logger.debug(
                "Failed to restore local iOS hook state after mutation failure",
                [
                    "artifact": .private(label),
                    "error.type": .type(of: error),
                ]
            )
            return false
        }
    }

    private static func bundleIDSet(_ value: String?) -> Set<String> {
        Set((value ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty })
    }

    private static let logger = TrailLogger(.ios, "hooks")
}

struct NetworkActivation: Sendable {
    let proxy: String
    let caInstalled: Bool
}

struct NetworkProbe: Sendable {
    let verified: Bool
    let trafficID: String?
    let processID: Int?
    let reason: String?

    init(
        verified: Bool,
        trafficID: String? = nil,
        processID: Int? = nil,
        reason: String? = nil
    ) {
        self.verified = verified
        self.trafficID = trafficID
        self.processID = processID
        self.reason = reason
    }
}

struct CameraHookActivation: Sendable {
    let configPath: String
    let handshakePath: String
    let requiresRelaunch: Bool
}

struct CameraHookProbe: Sendable {
    let verified: Bool
    let processID: Int?
    let captureState: CameraAppCaptureState?
    let reason: String?

    init(
        verified: Bool,
        processID: Int? = nil,
        captureState: CameraAppCaptureState? = nil,
        reason: String? = nil
    ) {
        self.verified = verified
        self.processID = processID
        self.captureState = captureState
        self.reason = reason
    }
}
