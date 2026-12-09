import Foundation
import TrailInstallation
import TrailLogging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct ClientDaemonStatePaths: Sendable, Hashable {
    let dataDirectory: URL

    var runtimeDirectory: URL {
        TrailPaths(dataHome: dataDirectory).runtime
    }

    var credentialsDirectory: URL {
        runtimeDirectory.appendingPathComponent("credentials", isDirectory: true)
    }

    var registryURL: URL {
        runtimeDirectory.appendingPathComponent("registry-v1.json", isDirectory: false)
    }

    var startupLockURL: URL {
        runtimeDirectory.appendingPathComponent("startup.lock", isDirectory: false)
    }
}

struct ClientDaemonRegistry: Codable, Sendable, Hashable {
    static let currentSchemaVersion: UInt16 = 1

    let schemaVersion: UInt16
    let protocolVersion: TrailProtocolVersion
    let pid: Int32
    let processStartIdentity: String
    let daemonBootID: String
    let baseURL: URL
    let canonicalHost: String
    let tokenRelativePath: String
    let createdAt: Date
    let readyAt: Date
    /// Which traild build registered (`TrailBuildIdentity`); absent from a daemon too old to say.
    let buildIdentity: String?
    let productVersion: TrailProductVersion?
    let executable: String?

    init(
        schemaVersion: UInt16,
        protocolVersion: TrailProtocolVersion,
        pid: Int32,
        processStartIdentity: String,
        daemonBootID: String,
        baseURL: URL,
        canonicalHost: String,
        tokenRelativePath: String,
        createdAt: Date,
        readyAt: Date,
        buildIdentity: String?,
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

struct LoadedDaemonState: Sendable, Hashable {
    let registry: ClientDaemonRegistry
    let endpoint: DaemonEndpoint
    var notice: DaemonCoexistence.Notice? = nil
}

enum ClientProcessIdentityEvidence: Sendable, Equatable {
    case matching
    case mismatchProven
    case indeterminate(String)
}

protocol ClientProcessIdentityReading: Sendable {
    func evidence(processID: Int32, expectedStartIdentity: String) throws
        -> ClientProcessIdentityEvidence
}

struct SystemClientProcessIdentityReader: ClientProcessIdentityReading {
    func evidence(
        processID: Int32,
        expectedStartIdentity: String
    ) throws -> ClientProcessIdentityEvidence {
        guard processID > 0 else { return .mismatchProven }

#if os(macOS)
        var information = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &information, size)
        if read == size, information.pbi_pid == UInt32(processID) {
            let observed = "darwin:\(processID):\(information.pbi_start_tvsec):\(information.pbi_start_tvusec)"
            return observed == expectedStartIdentity ? .matching : .mismatchProven
        }
        if kill(processID, 0) == -1, errno == ESRCH {
            return .mismatchProven
        }
        return .indeterminate("darwin_process_identity_unavailable")
#elseif canImport(Darwin)
        // iPhone and iPad never start or replace a daemon, so they never check one's process.
        return .indeterminate("process_identity_unavailable_on_platform")
#elseif canImport(Glibc)
        let path = "/proc/\(processID)/stat"
        do {
            let contents = try String(contentsOfFile: path, encoding: .utf8)
            guard let commandEnd = contents.lastIndex(of: ")") else {
                return .indeterminate("linux_proc_stat_malformed")
            }
            let fields = contents[contents.index(after: commandEnd)...]
                .split(whereSeparator: \.isWhitespace)
            guard fields.count > 19, let ticks = UInt64(fields[19]) else {
                return .indeterminate("linux_proc_start_ticks_missing")
            }
            let observed = "linux:\(processID):\(ticks)"
            return observed == expectedStartIdentity ? .matching : .mismatchProven
        } catch {
            if kill(processID, 0) == -1, errno == ESRCH {
                return .mismatchProven
            }
            return .indeterminate("linux_process_identity_unavailable")
        }
#else
        return .indeterminate("process_identity_unsupported")
#endif
    }
}

struct ClientDaemonStateStore: Sendable {
    private static let maximumFileSize = 64 * 1_024
    private static let logger = TrailLogger(.client, "daemon-state")
    let paths: ClientDaemonStatePaths

    func loadRegistry() throws -> ClientDaemonRegistry? {
        guard FileManager.default.fileExists(atPath: paths.registryURL.path) else {
            return nil
        }
        let registryData = try secureRead(paths.registryURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let registry: ClientDaemonRegistry
        do {
            registry = try decoder.decode(ClientDaemonRegistry.self, from: registryData)
        } catch {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon registry is invalid.",
                details: [.init(key: "reason", value: "registry_decode_failed")]
            )
        }
        _ = try validate(registry)
        return registry
    }

    func load(exactly expectedRegistry: ClientDaemonRegistry) throws -> LoadedDaemonState {
        guard let registry = try loadRegistry(), registry == expectedRegistry else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon registry changed while its credential was being loaded.",
                retryable: true
            )
        }
        let tokenURL = try validate(registry)
        try validateSecureDirectory(paths.credentialsDirectory)
        let tokenData = try secureRead(tokenURL)
        guard tokenData.count == 64,
              tokenData.allSatisfy(Self.isLowercaseHexDigit),
              let token = String(data: tokenData, encoding: .utf8)
        else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon credential is invalid."
            )
        }
        return LoadedDaemonState(
            registry: registry,
            endpoint: DaemonEndpoint(
                baseURL: registry.baseURL,
                canonicalHost: registry.canonicalHost,
                bearerToken: token,
                daemonBootID: registry.daemonBootID,
                processID: registry.pid,
                protocolVersion: registry.protocolVersion
            )
        )
    }

    @discardableResult
    func removeStaleStateIfProven(
        exactly stale: ClientDaemonRegistry,
        whileHolding lock: ClientStartupLock,
        identityReader: any ClientProcessIdentityReading
    ) throws -> Bool {
        guard lock.isHeld, lock.url.standardizedFileURL == paths.startupLockURL.standardizedFileURL
        else {
            throw TrailClientError(
                code: .internal,
                message: "The startup lock is required before stale daemon cleanup."
            )
        }
        guard let first = try loadRegistry(), first == stale else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon registry changed during stale-state cleanup.",
                retryable: true
            )
        }
        guard try identityReader.evidence(
            processID: first.pid,
            expectedStartIdentity: first.processStartIdentity
        ) == .mismatchProven else {
            return false
        }

        // Re-read and prove the process mismatch a second time while startup.lock is held.
        // A PID may be reused and a different client may have published a new registry between
        // the initial observation and lock acquisition.
        guard let current = try loadRegistry(), current == first else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon registry changed during stale-state cleanup.",
                retryable: true
            )
        }
        guard try identityReader.evidence(
            processID: current.pid,
            expectedStartIdentity: current.processStartIdentity
        ) == .mismatchProven else {
            return false
        }

        let tokenURL = try validate(current)
        try removeIfPresent(paths.registryURL)
        try removeIfPresent(tokenURL)
        return true
    }

    private func validate(_ registry: ClientDaemonRegistry) throws -> URL {
        guard registry.schemaVersion == ClientDaemonRegistry.currentSchemaVersion,
              registry.pid > 0,
              processIdentityPID(registry.processStartIdentity) == registry.pid,
              !registry.daemonBootID.isEmpty,
              isSafePathComponent(registry.daemonBootID),
              registry.createdAt <= registry.readyAt
        else {
            throw invalidRegistry("metadata")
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
            throw invalidRegistry("loopback_endpoint")
        }
        let expectedTokenPath = "credentials/\(registry.daemonBootID).token"
        guard registry.tokenRelativePath == expectedTokenPath
        else {
            throw invalidRegistry("token_path")
        }
        let tokenURL = paths.runtimeDirectory
            .appendingPathComponent(registry.tokenRelativePath, isDirectory: false)
            .standardizedFileURL
        let credentialsRoot = paths.credentialsDirectory.standardizedFileURL.path + "/"
        guard tokenURL.path.hasPrefix(credentialsRoot) else {
            throw invalidRegistry("token_path_escape")
        }
        try validateSecureDirectory(paths.runtimeDirectory)
        return tokenURL
    }

    private func processIdentityPID(_ identity: String) -> Int32? {
        let components = identity.split(separator: ":", omittingEmptySubsequences: false)
        guard let source = components.first else { return nil }

        switch source {
        case "darwin":
            guard components.count == 4,
                  let processID = Int32(components[1]), processID > 0,
                  let seconds = UInt64(components[2]),
                  let microseconds = UInt64(components[3]), microseconds < 1_000_000,
                  identity == "darwin:\(processID):\(seconds):\(microseconds)"
            else {
                return nil
            }
            return processID
        case "linux":
            guard components.count == 3,
                  let processID = Int32(components[1]), processID > 0,
                  let ticks = UInt64(components[2]),
                  identity == "linux:\(processID):\(ticks)"
            else {
                return nil
            }
            return processID
        default:
            return nil
        }
    }

    private func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { character in
            (character >= 48 && character <= 57)
                || (character >= 65 && character <= 90)
                || (character >= 97 && character <= 122)
                || character == 45
                || character == 46
                || character == 95
        }
    }

    private static func isLowercaseHexDigit(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
    }

    private func invalidRegistry(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .daemonUnavailable,
            message: "The daemon registry failed validation.",
            details: [.init(key: "field", value: field)]
        )
    }

    private func secureRead(_ url: URL) throws -> Data {
#if canImport(Darwin) || canImport(Glibc)
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "A protected daemon state file could not be opened."
            )
        }
        defer { Self.closeBestEffort(descriptor, path: url.path) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(),
              (status.st_mode & 0o077) == 0,
              status.st_size >= 0,
              status.st_size <= Self.maximumFileSize
        else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "A protected daemon state file has unsafe ownership or permissions."
            )
        }
        var result = Data()
        result.reserveCapacity(Int(status.st_size))
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "A protected daemon state file could not be read."
                )
            }
            guard result.count + count <= Self.maximumFileSize else {
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "A protected daemon state file is too large."
                )
            }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
#else
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "Secure local daemon state is unavailable on this host."
        )
#endif
    }

    private func validateSecureDirectory(_ url: URL) throws {
#if canImport(Darwin) || canImport(Glibc)
        var status = stat()
        guard lstat(url.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(),
              (status.st_mode & 0o077) == 0
        else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon state directory has unsafe ownership or permissions."
            )
        }
#else
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "Secure local daemon state is unavailable on this host."
        )
#endif
    }

    private func removeIfPresent(_ url: URL) throws {
#if canImport(Darwin) || canImport(Glibc)
        guard unlink(url.path) == 0 else {
            if errno == ENOENT { return }
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "Stale daemon state could not be removed.",
                details: [.init(key: "reason", value: "state_unlink_failed")]
            )
        }
#else
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "Secure local daemon state is unavailable on this host."
        )
#endif
    }

#if canImport(Darwin) || canImport(Glibc)
    private static func closeBestEffort(_ descriptor: Int32, path: String) {
        guard close(descriptor) != 0 else { return }
        let code = errno
        logger.debug(
            "Best-effort protected daemon state descriptor close failed.",
            ["path": .private(path), "errno": .public(code)]
        )
    }
#endif
}
