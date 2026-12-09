import Foundation
import TrailInstallation
import TrailRuntime

struct DaemonStatePaths: Sendable, Hashable {
    let rootDirectory: URL

    var runtimeDirectory: URL {
        TrailPaths(dataHome: rootDirectory).runtime
    }

    var credentialsDirectory: URL {
        runtimeDirectory.appendingPathComponent("credentials", isDirectory: true)
    }

    var startupLockURL: URL {
        runtimeDirectory.appendingPathComponent("startup.lock", isDirectory: false)
    }

    var daemonLockURL: URL {
        runtimeDirectory.appendingPathComponent("daemon.lock", isDirectory: false)
    }

    var registryURL: URL {
        runtimeDirectory.appendingPathComponent("registry-v1.json", isDirectory: false)
    }

    func tokenRelativePath(daemonBootID: String) throws -> String {
        guard Self.isSafePathComponent(daemonBootID) else {
            throw DaemonInfrastructureError.invalidRegistry("invalid_daemon_boot_id")
        }
        return "credentials/\(daemonBootID).token"
    }

    func tokenURL(daemonBootID: String) throws -> URL {
        try tokenURL(relativePath: tokenRelativePath(daemonBootID: daemonBootID))
    }

    func tokenURL(relativePath: String) throws -> URL {
        let prefix = "credentials/"
        let suffix = ".token"
        guard relativePath.hasPrefix(prefix), relativePath.hasSuffix(suffix) else {
            throw DaemonInfrastructureError.invalidRegistry("invalid_token_relative_path")
        }
        let component = String(relativePath.dropFirst(prefix.count).dropLast(suffix.count))
        guard Self.isSafePathComponent(component),
              relativePath == "credentials/\(component).token"
        else {
            throw DaemonInfrastructureError.invalidRegistry("invalid_token_relative_path")
        }

        let resolved = runtimeDirectory.appendingPathComponent(relativePath).standardizedFileURL
        guard resolved.deletingLastPathComponent() == credentialsDirectory.standardizedFileURL else {
            throw DaemonInfrastructureError.invalidRegistry("token_path_escapes_runtime_root")
        }
        return resolved
    }

    private static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { character in
            (character >= 48 && character <= 57)
                || (character >= 65 && character <= 90)
                || (character >= 97 && character <= 122)
                || character == 45
                || character == 46
                || character == 95
        }
    }
}

struct DaemonRegistry: Codable, Sendable, Hashable {
    static let currentSchemaVersion: UInt16 = 1

    let schemaVersion: UInt16
    let protocolVersion: ProtocolVersion
    let pid: Int32
    let processStartIdentity: DaemonProcessStartIdentity
    let daemonBootID: String
    let baseURL: URL
    let canonicalHost: String
    let tokenRelativePath: String
    let createdAt: Date
    let readyAt: Date
    /// Which traild build this is (`TrailBuildIdentity`). A client from another build replaces
    /// this daemon with its own instead of talking to it.
    let buildIdentity: String?
    let productVersion: TrailProductVersion?
    let executable: String?

    init(
        schemaVersion: UInt16 = Self.currentSchemaVersion,
        protocolVersion: ProtocolVersion,
        pid: Int32,
        processStartIdentity: DaemonProcessStartIdentity,
        daemonBootID: String,
        baseURL: URL,
        canonicalHost: String,
        tokenRelativePath: String,
        createdAt: Date,
        readyAt: Date,
        buildIdentity: String? = TrailBuildIdentity.current,
        productVersion: TrailProductVersion? = nil,
        executable: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.protocolVersion = protocolVersion
        self.pid = pid
        self.processStartIdentity = processStartIdentity
        self.daemonBootID = daemonBootID
        self.baseURL = baseURL
        self.canonicalHost = canonicalHost
        self.tokenRelativePath = tokenRelativePath
        self.createdAt = createdAt
        self.readyAt = readyAt
        self.buildIdentity = buildIdentity
        self.productVersion = productVersion
        self.executable = executable
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case protocolVersion
        case pid
        case processStartIdentity
        case daemonBootID = "daemonBootId"
        case baseURL = "baseUrl"
        case canonicalHost
        case tokenRelativePath
        case createdAt
        case readyAt
        case buildIdentity
        case productVersion
        case executable
    }
}

enum DaemonRegistryIdentityStatus: Sendable, Equatable {
    case matching
    case staleProven
}

struct DaemonRegistryStore: Sendable {
    private static let maximumRegistryByteCount = 64 * 1_024

    let paths: DaemonStatePaths

    func write(_ registry: DaemonRegistry) throws {
        try validate(registry)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(registry)
        try DaemonSecureFile.writeAtomically(data, to: paths.registryURL)
    }

    func read() throws -> DaemonRegistry {
        let data = try DaemonSecureFile.readUserOnly(
            paths.registryURL,
            maximumByteCount: Self.maximumRegistryByteCount
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let registry: DaemonRegistry
        do {
            registry = try decoder.decode(DaemonRegistry.self, from: data)
        } catch {
            throw DaemonInfrastructureError.invalidRegistry(
                "json_decode_failed_\(String(describing: error))"
            )
        }
        try validate(registry)
        return registry
    }

    func identityStatus(
        for registry: DaemonRegistry,
        using reader: any DaemonProcessIdentityReading
    ) throws -> DaemonRegistryIdentityStatus {
        switch try reader.lookup(processID: registry.pid) {
        case .notRunning:
            return .staleProven
        case let .running(observed):
            return observed == registry.processStartIdentity ? .matching : .staleProven
        }
    }

    @discardableResult
    func removeStaleStateIfProven(
        whileHoldingStartupLock lock: DaemonInterprocessLock,
        using reader: any DaemonProcessIdentityReading
    ) throws -> Bool {
        guard lock.isHeld,
              lock.lockURL.standardizedFileURL == paths.startupLockURL.standardizedFileURL
        else {
            throw DaemonInfrastructureError.invalidState("matching_startup_lock_is_required")
        }

        let first = try read()
        guard try identityStatus(for: first, using: reader) == .staleProven else {
            return false
        }

        // Re-read under startup.lock so cleanup cannot act on a registry that changed after proof.
        let current = try read()
        guard current == first else {
            throw DaemonInfrastructureError.invalidState("registry_changed_during_stale_cleanup")
        }
        guard try identityStatus(for: current, using: reader) == .staleProven else {
            return false
        }

        let tokenURL = try paths.tokenURL(relativePath: current.tokenRelativePath)
        try DaemonSecureFile.removeIfPresent(paths.registryURL)
        try DaemonSecureFile.removeIfPresent(tokenURL)
        return true
    }

    func validate(_ registry: DaemonRegistry) throws {
        guard registry.schemaVersion == DaemonRegistry.currentSchemaVersion else {
            throw DaemonInfrastructureError.invalidRegistry("unsupported_schema_version")
        }
        guard registry.pid > 0 else {
            throw DaemonInfrastructureError.invalidRegistry("non_positive_pid")
        }
        guard registry.processStartIdentity.processID == registry.pid else {
            throw DaemonInfrastructureError.invalidRegistry("process_identity_pid_mismatch")
        }
        let expectedRelativePath = try paths.tokenRelativePath(daemonBootID: registry.daemonBootID)
        guard registry.tokenRelativePath == expectedRelativePath else {
            throw DaemonInfrastructureError.invalidRegistry("unexpected_token_relative_path")
        }
        guard registry.createdAt <= registry.readyAt else {
            throw DaemonInfrastructureError.invalidRegistry("ready_at_precedes_created_at")
        }
        guard registry.baseURL.scheme == "http",
              registry.baseURL.host == "127.0.0.1",
              let port = registry.baseURL.port,
              (1...65_535).contains(port),
              registry.baseURL.user == nil,
              registry.baseURL.password == nil,
              registry.baseURL.query == nil,
              registry.baseURL.fragment == nil,
              registry.baseURL.path.isEmpty || registry.baseURL.path == "/",
              registry.baseURL.absoluteString == "http://127.0.0.1:\(port)"
                || registry.baseURL.absoluteString == "http://127.0.0.1:\(port)/",
              registry.canonicalHost == "127.0.0.1:\(port)"
        else {
            throw DaemonInfrastructureError.invalidRegistry("base_url_is_not_exact_loopback")
        }
    }
}
