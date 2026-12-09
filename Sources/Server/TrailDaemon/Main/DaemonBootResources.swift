import Foundation
import Synchronization
import TrailInstallation
import TrailRuntime

final class DaemonBootResources: Sendable {
    private struct State: Sendable {
        var registry: DaemonRegistry?
        var cleaned = false
    }

    private static let logger = TrailLogger(.daemon, "boot-resources")

    let configuration: TrailDaemonConfiguration
    let paths: DaemonStatePaths
    let daemonBootID: String
    let processID: Int32
    let processStartIdentity: DaemonProcessStartIdentity
    let bearerToken: DaemonBearerToken
    let createdAt: Date

    private let daemonLock: DaemonInterprocessLock
    private let tokenStore: DaemonTokenStore
    private let registryStore: DaemonRegistryStore
    private let state = Mutex(State())

    private init(
        configuration: TrailDaemonConfiguration,
        paths: DaemonStatePaths,
        daemonBootID: String,
        processID: Int32,
        processStartIdentity: DaemonProcessStartIdentity,
        bearerToken: DaemonBearerToken,
        daemonLock: DaemonInterprocessLock,
        tokenStore: DaemonTokenStore,
        registryStore: DaemonRegistryStore,
        createdAt: Date
    ) {
        self.configuration = configuration
        self.paths = paths
        self.daemonBootID = daemonBootID
        self.processID = processID
        self.processStartIdentity = processStartIdentity
        self.bearerToken = bearerToken
        self.daemonLock = daemonLock
        self.tokenStore = tokenStore
        self.registryStore = registryStore
        self.createdAt = createdAt
    }

    deinit {
        assert(
            state.withLock { $0.cleaned },
            "DaemonBootResources must be cleaned explicitly."
        )
    }

    static func prepare(configuration: TrailDaemonConfiguration) throws -> DaemonBootResources {
        let paths = DaemonStatePaths(rootDirectory: configuration.dataDirectory)
        let processReader = SystemDaemonProcessIdentityReader()
        var startupLock: DaemonInterprocessLock?

        if !configuration.managedLaunch {
            let acquiredStartupLock = try DaemonInterprocessLock.acquire(at: paths.startupLockURL)
            startupLock = acquiredStartupLock
            do {
                if FileManager.default.fileExists(atPath: paths.registryURL.path) {
                    let store = DaemonRegistryStore(paths: paths)
                    let removed = try store.removeStaleStateIfProven(
                        whileHoldingStartupLock: acquiredStartupLock,
                        using: processReader
                    )
                    guard removed else {
                        throw DaemonInfrastructureError.invalidState("daemon_already_running")
                    }
                }
            } catch {
                try startupLock?.release()
                throw error
            }
        }

        let daemonLock: DaemonInterprocessLock
        do {
            daemonLock = try DaemonInterprocessLock.acquire(at: paths.daemonLockURL)
            try startupLock?.release()
            startupLock = nil
        } catch {
            try startupLock?.release()
            throw error
        }

        let daemonBootID = UUID().uuidString.lowercased()
        let tokenURL = try paths.tokenURL(daemonBootID: daemonBootID)
        let tokenStore = DaemonTokenStore(tokenURL: tokenURL)
        do {
            let token = try tokenStore.createPerBootToken()
            let processID = Int32(ProcessInfo.processInfo.processIdentifier)
            let processIdentity = try processReader.current()
            return DaemonBootResources(
                configuration: configuration,
                paths: paths,
                daemonBootID: daemonBootID,
                processID: processID,
                processStartIdentity: processIdentity,
                bearerToken: token,
                daemonLock: daemonLock,
                tokenStore: tokenStore,
                registryStore: DaemonRegistryStore(paths: paths),
                createdAt: Date()
            )
        } catch {
            do {
                try DaemonSecureFile.removeIfPresent(tokenURL)
            } catch {
                Self.logger.debug(
                    "Failed to remove a partial per-boot token.",
                    ["path": .private(tokenURL.path), "error": .error(error)]
                )
            }
            try daemonLock.release()
            throw error
        }
    }

    func publishReady(port: Int, readyAt: Date = Date()) throws -> DaemonRegistry {
        guard (1...65_535).contains(port) else {
            throw DaemonInfrastructureError.invalidState("listener_port_is_invalid")
        }
        let registry = try DaemonRegistry(
            protocolVersion: .current,
            pid: processID,
            processStartIdentity: processStartIdentity,
            daemonBootID: daemonBootID,
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            canonicalHost: "127.0.0.1:\(port)",
            tokenRelativePath: paths.tokenRelativePath(daemonBootID: daemonBootID),
            createdAt: createdAt,
            readyAt: readyAt,
            productVersion: .current,
            executable: TrailExecutable.current?.path
        )
        try registryStore.write(registry)
        state.withLock { current in
            precondition(current.registry == nil, "The daemon registry can only be published once.")
            current.registry = registry
        }
        return registry
    }

    /// Removes only this boot's files and releases the lifetime lock last.
    func cleanup() -> [String] {
        let shouldClean = state.withLock { current -> Bool in
            guard !current.cleaned else { return false }
            current.cleaned = true
            return true
        }
        guard shouldClean else { return [] }

        var failures: [String] = []
        let published = state.withLock { $0.registry }
        if let published {
            do {
                if FileManager.default.fileExists(atPath: paths.registryURL.path) {
                    let current = try registryStore.read()
                    guard current.daemonBootID == published.daemonBootID else {
                        throw DaemonInfrastructureError.invalidState("registry_boot_changed_before_cleanup")
                    }
                    try DaemonSecureFile.removeIfPresent(paths.registryURL)
                }
            } catch {
                failures.append("registry:\(String(describing: error))")
                Self.logger.debug(
                    "Daemon registry cleanup failed.",
                    ["error": .error(error)]
                )
            }
        }
        do {
            try DaemonSecureFile.removeIfPresent(tokenStore.tokenURL)
        } catch {
            failures.append("token:\(String(describing: error))")
            Self.logger.debug(
                "Daemon token cleanup failed.",
                ["error": .error(error)]
            )
        }
        do {
            try daemonLock.release()
        } catch {
            failures.append("lock:\(String(describing: error))")
            Self.logger.debug(
                "Daemon lifetime lock release failed.",
                ["error": .error(error)]
            )
        }
        return failures
    }
}
