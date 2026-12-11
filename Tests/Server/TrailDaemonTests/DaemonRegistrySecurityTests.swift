import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc

#if canImport(Darwin)
    private let registryIdentityPrefix = "uuid:"
#else
    private let registryIdentityPrefix = "file:"
#endif
#endif

@Suite("Daemon registry and local security")
struct DaemonRegistrySecurityTests {
    @Test("Registry v1 round trips with and without installation metadata", arguments: [false, true])
    func installationMetadataRoundTrip(hasInstallationMetadata: Bool) throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(
            paths: DaemonStatePaths(rootDirectory: root),
            hasInstallationMetadata: hasInstallationMetadata
        )
        let data = try JSONEncoder().encode(registry)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((fields["productVersion"] != nil) == hasInstallationMetadata)
        #expect((fields["executable"] != nil) == hasInstallationMetadata)
        #expect(try JSONDecoder().decode(DaemonRegistry.self, from: data) == registry)
    }

    @Test("per-boot bearer tokens contain 256 random bits and never describe themselves")
    func secureTokenGeneration() throws {
        let first = DaemonBearerToken.generate()
        let second = DaemonBearerToken.generate()

        #expect(first.rawValue.utf8.count == 64)
        #expect(first.rawValue.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(first != second)
        #expect(first.description == "<redacted>")
        #expect(first.matches(candidate: first.rawValue))
        #expect(!first.matches(candidate: second.rawValue))
        #expect(!first.matches(candidate: first.rawValue + "0"))
        #expect(!first.matches(candidate: String(first.rawValue.dropLast())))
        #expect(throws: DaemonInfrastructureError.self) {
            _ = try DaemonBearerToken(rawValue: String(repeating: "g", count: 64))
        }
    }

    @Test("registry JSON matches the versioned contract")
    func registryContractShape() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(paths: DaemonStatePaths(rootDirectory: root))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(registry)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(Set(object.keys) == Set([
            "schemaVersion", "protocolVersion", "pid", "processStartIdentity",
            "daemonBootId", "baseUrl", "canonicalHost", "tokenRelativePath",
            "createdAt", "readyAt", "buildIdentity",
        ]))
        // The registry says which build it is: a Mach-O UUID on the Mac, size and mtime where the
        // executable has none to read (ELF on Linux).
        #expect((object["buildIdentity"] as? String)?.hasPrefix(registryIdentityPrefix) == true)
        #expect(object["pid"] as? Int == 42)
        #expect(object["processStartIdentity"] as? String == testIdentity.rawValue)
        #expect(object["daemonBootId"] as? String == testDaemonBootID)
        #expect(object["tokenRelativePath"] as? String == testTokenRelativePath)
    }

#if canImport(Darwin) || canImport(Glibc)
    @Test("token and registry writes are atomic and user-only")
    func secureAtomicPersistence() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = DaemonStatePaths(rootDirectory: root)
        let tokenURL = try paths.tokenURL(daemonBootID: testDaemonBootID)

        let token = try DaemonTokenStore(tokenURL: tokenURL).createPerBootToken()
        #expect(try DaemonTokenStore(tokenURL: tokenURL).read() == token)

        let registry = try makeRegistry(paths: paths)
        let store = DaemonRegistryStore(paths: paths)
        try store.write(registry)
        let decoded = try store.read()

        #expect(decoded == registry)
        #expect(try permissions(at: paths.runtimeDirectory) == 0o700)
        #expect(try permissions(at: paths.credentialsDirectory) == 0o700)
        #expect(try permissions(at: tokenURL) == 0o600)
        #expect(try permissions(at: paths.registryURL) == 0o600)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: paths.runtimeDirectory.path)
                .allSatisfy { !$0.hasSuffix(".tmp") }
        )
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: paths.credentialsDirectory.path)
                .allSatisfy { !$0.hasSuffix(".tmp") }
        )
    }

    @Test("user-readable files with group or world access are rejected")
    func insecurePermissionsAreRejected() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = DaemonStatePaths(rootDirectory: root)
        let tokenURL = try paths.tokenURL(daemonBootID: testDaemonBootID)
        _ = try DaemonTokenStore(tokenURL: tokenURL).createPerBootToken()
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o644)],
            ofItemAtPath: tokenURL.path
        )

        #expect(throws: DaemonInfrastructureError.self) {
            _ = try DaemonTokenStore(tokenURL: tokenURL).read()
        }
    }

    @Test("registry and token files owned by another user are rejected")
    func differentUserOwnershipIsRejected() throws {
        let currentUserID = geteuid()
        let differentUserID = currentUserID == uid_t.max ? currentUserID - 1 : currentUserID + 1

        try DaemonSecureFile.validateOwnership(
            observedUserID: currentUserID,
            effectiveUserID: currentUserID,
            resource: .file
        )
        #expect(throws: DaemonInfrastructureError.self) {
            try DaemonSecureFile.validateOwnership(
                observedUserID: differentUserID,
                effectiveUserID: currentUserID,
                resource: .file
            )
        }
        #expect(throws: DaemonInfrastructureError.self) {
            try DaemonSecureFile.validateOwnership(
                observedUserID: differentUserID,
                effectiveUserID: currentUserID,
                resource: .directory
            )
        }
    }

    @Test("the daemon lifetime lock is exclusive and explicitly reusable")
    func exclusiveInterprocessLock() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let lockURL = DaemonStatePaths(rootDirectory: root).daemonLockURL
        let first = try DaemonInterprocessLock.acquire(at: lockURL)
        defer { try? first.release() }

        #expect(first.isHeld)
        #expect(throws: DaemonInfrastructureError.self) {
            // A contended acquire that wrongly succeeds must not leak the lock it took.
            let contender = try DaemonInterprocessLock.acquire(at: lockURL)
            try? contender.release()
        }

        try first.release()
        #expect(!first.isHeld)
        let second = try DaemonInterprocessLock.acquire(at: lockURL)
        defer { try? second.release() }
        try second.release()
        #expect(try permissions(at: lockURL) == 0o600)
    }

    @Test("stale cleanup requires startup.lock and two process identity proofs")
    func staleCleanupIsFencedByProcessStartIdentity() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = DaemonStatePaths(rootDirectory: root)
        let tokenURL = try paths.tokenURL(daemonBootID: testDaemonBootID)
        _ = try DaemonTokenStore(tokenURL: tokenURL).createPerBootToken()
        let registry = try makeRegistry(paths: paths)
        let store = DaemonRegistryStore(paths: paths)
        try store.write(registry)

        let lock = try DaemonInterprocessLock.acquire(at: paths.startupLockURL)
        // Release is idempotent: this covers early exits; the explicit release below stays on the happy path.
        defer { try? lock.release() }
        let matching = StubIdentityReader(result: .running(registry.processStartIdentity))
        #expect(
            try !store.removeStaleStateIfProven(
                whileHoldingStartupLock: lock,
                using: matching
            )
        )
        #expect(FileManager.default.fileExists(atPath: paths.registryURL.path))
        #expect(FileManager.default.fileExists(atPath: tokenURL.path))

        let reusedPID = StubIdentityReader(
            result: .running(
                .darwin(
                    processID: 42,
                    startSeconds: testStartSeconds + 1,
                    startMicroseconds: testStartMicroseconds
                )
            )
        )
        #expect(
            try store.removeStaleStateIfProven(
                whileHoldingStartupLock: lock,
                using: reusedPID
            )
        )
        #expect(!FileManager.default.fileExists(atPath: paths.registryURL.path))
        #expect(!FileManager.default.fileExists(atPath: tokenURL.path))
        try lock.release()
    }

    @Test("an unproven process identity never removes daemon state")
    func identityFailurePreservesState() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = DaemonStatePaths(rootDirectory: root)
        let tokenURL = try paths.tokenURL(daemonBootID: testDaemonBootID)
        _ = try DaemonTokenStore(tokenURL: tokenURL).createPerBootToken()
        try DaemonRegistryStore(paths: paths).write(makeRegistry(paths: paths))
        let lock = try DaemonInterprocessLock.acquire(at: paths.startupLockURL)
        // Release is idempotent: this covers early exits; the explicit release below stays on the happy path.
        defer { try? lock.release() }

        #expect(throws: DaemonInfrastructureError.self) {
            _ = try DaemonRegistryStore(paths: paths).removeStaleStateIfProven(
                whileHoldingStartupLock: lock,
                using: StubIdentityReader(errorReason: "permission_denied")
            )
        }
        #expect(FileManager.default.fileExists(atPath: paths.registryURL.path))
        #expect(FileManager.default.fileExists(atPath: tokenURL.path))
        try lock.release()
    }

    @Test("the system reader returns the current process start identity")
    func currentProcessIdentity() throws {
        let reader = SystemDaemonProcessIdentityReader()
        let current = try reader.current()
        let processID = Int32(ProcessInfo.processInfo.processIdentifier)

        #expect(try reader.lookup(processID: processID) == .running(current))
    }
#endif

    @Test("local request policy requires exact host, no Origin, and the bearer token")
    func strictRequestSecurityPolicy() throws {
        let token = DaemonBearerToken.generate()
        let policy = DaemonRequestSecurityPolicy(
            expectedHost: "127.0.0.1:49152",
            bearerToken: token
        )

        try policy.validate(
            host: "127.0.0.1:49152",
            origin: nil,
            authorization: "Bearer \(token.rawValue)"
        )
        #expect(throws: DaemonRequestSecurityPolicy.Rejection.forbiddenHost) {
            try policy.validate(
                host: "localhost:49152",
                origin: nil,
                authorization: "Bearer \(token.rawValue)"
            )
        }
        #expect(throws: DaemonRequestSecurityPolicy.Rejection.forbiddenOrigin) {
            try policy.validate(
                host: "127.0.0.1:49152",
                origin: "",
                authorization: "Bearer \(token.rawValue)"
            )
        }
        #expect(throws: DaemonRequestSecurityPolicy.Rejection.unauthenticated) {
            try policy.validate(
                host: "127.0.0.1:49152",
                origin: nil,
                authorization: "Bearer wrong"
            )
        }
    }

    @Test("registry rejects endpoint mismatch and token path escape")
    func strictRegistryValidation() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = DaemonStatePaths(rootDirectory: root)
        let store = DaemonRegistryStore(paths: paths)

        let remote = try makeRegistry(
            paths: paths,
            baseURL: try #require(URL(string: "http://localhost:49152"))
        )
        #expect(throws: DaemonInfrastructureError.self) {
            try store.write(remote)
        }

        let wrongToken = DaemonRegistry(
            protocolVersion: .current,
            pid: 42,
            processStartIdentity: testIdentity,
            daemonBootID: testDaemonBootID,
            baseURL: testBaseURL,
            canonicalHost: "127.0.0.1:49152",
            tokenRelativePath: "credentials/other.token",
            createdAt: testCreatedDate,
            readyAt: testReadyDate
        )
        #expect(throws: DaemonInfrastructureError.self) {
            try store.write(wrongToken)
        }
        #expect(throws: DaemonInfrastructureError.self) {
            _ = try paths.tokenURL(relativePath: "credentials/../escaped.token")
        }
    }
}

private struct StubIdentityReader: DaemonProcessIdentityReading {
    let result: DaemonProcessIdentityLookup?
    let errorReason: String?

    init(result: DaemonProcessIdentityLookup) {
        self.result = result
        self.errorReason = nil
    }

    init(errorReason: String) {
        self.result = nil
        self.errorReason = errorReason
    }

    func lookup(processID: Int32) throws -> DaemonProcessIdentityLookup {
        if let errorReason {
            throw DaemonInfrastructureError.processIdentityUnavailable(
                processID: processID,
                reason: errorReason
            )
        }
        guard let result else {
            throw DaemonInfrastructureError.invalidState("stub_identity_result_missing")
        }
        return result
    }
}

private let testDaemonBootID = "daemon-01J4A5P9X4QJXG2FQ9Q6G7V0P3"
private let testTokenRelativePath = "credentials/\(testDaemonBootID).token"
private let testStartSeconds: UInt64 = 1_722_524_400
private let testStartMicroseconds: UInt64 = 125_000
private let testIdentity = DaemonProcessStartIdentity.darwin(
    processID: 42,
    startSeconds: testStartSeconds,
    startMicroseconds: testStartMicroseconds
)
private let testCreatedDate = Date(timeIntervalSince1970: 1_786_089_600)
private let testReadyDate = Date(timeIntervalSince1970: 1_786_089_601)
private let testBaseURL = URL(string: "http://127.0.0.1:49152")!

private func makeRegistry(
    paths: DaemonStatePaths,
    baseURL: URL = testBaseURL,
    hasInstallationMetadata: Bool = false
) throws -> DaemonRegistry {
    DaemonRegistry(
        protocolVersion: .current,
        pid: 42,
        processStartIdentity: testIdentity,
        daemonBootID: testDaemonBootID,
        baseURL: baseURL,
        canonicalHost: "127.0.0.1:49152",
        tokenRelativePath: try paths.tokenRelativePath(daemonBootID: testDaemonBootID),
        createdAt: testCreatedDate,
        readyAt: testReadyDate,
        productVersion: hasInstallationMetadata ? .current : nil,
        executable: hasInstallationMetadata ? "/opt/trail/traild" : nil
    )
}

private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "trail-daemon-security-tests-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func removeTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Failed to remove test directory \(directory.path): \(error)")
    }
}

#if canImport(Darwin) || canImport(Glibc)
private func permissions(at file: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    guard let value = attributes[.posixPermissions] as? NSNumber else {
        throw DaemonInfrastructureError.invalidState("missing_posix_permissions")
    }
    return value.intValue
}
#endif
