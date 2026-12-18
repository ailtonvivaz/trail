import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Foreign watch stream relay")
struct ForeignWatchStreamRelayTests {
    @Test("A holder folder without a running daemon fails holder_not_running and stays untouched")
    func holderNotRunningLeavesFolderUntouched() throws {
        let holderHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-watch-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: holderHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: holderHome) }

        let error = #expect(throws: TrailError.self) {
            _ = try ForeignWatchStreamRelay.resolveEndpoint(holderDataHome: holderHome)
        }
        let failure = try #require(error)
        #expect(failure.code == .daemonUnavailable)
        #expect(!failure.retryable)
        #expect(failure.details.first { $0.key == "reason" }?.value == "holder_not_running")
        #expect(try FileManager.default.contentsOfDirectory(atPath: holderHome.path).isEmpty)
    }

    @Test("A holder with a dead PID or mismatched protocol fails without starting anything")
    func stalePidAndProtocolMismatchFailClosed() throws {
        let holderHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-watch-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: holderHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: holderHome) }

        let paths = DaemonStatePaths(rootDirectory: holderHome)
        let store = DaemonRegistryStore(paths: paths)
        let bootID = "boot-foreign"
        let identity = try DaemonProcessStartIdentity(rawValue: "darwin:99999:123:456")
        let now = Date()
        let tokenURL = try paths.tokenURL(daemonBootID: bootID)
        try DaemonSecureFile.writeAtomically(Data("secret-token".utf8), to: tokenURL)

        let deadRegistry = DaemonRegistry(
            protocolVersion: .current,
            pid: identity.processID,
            processStartIdentity: identity,
            daemonBootID: bootID,
            baseURL: URL(string: "http://127.0.0.1:49152")!,
            canonicalHost: "127.0.0.1:49152",
            tokenRelativePath: try paths.tokenRelativePath(daemonBootID: bootID),
            createdAt: now,
            readyAt: now
        )
        try store.write(deadRegistry)

        let deadError = #expect(throws: TrailError.self) {
            _ = try ForeignWatchStreamRelay.resolveEndpoint(
                holderDataHome: holderHome,
                processIdentityReader: StubIdentityReader(lookupResult: .notRunning),
                currentPID: 1
            )
        }
        #expect(deadError?.code == .daemonUnavailable)
        #expect(deadError?.retryable == false)

        let oldProtocol = DaemonRegistry(
            protocolVersion: ProtocolVersion(major: 0, minor: 1),
            pid: identity.processID,
            processStartIdentity: identity,
            daemonBootID: bootID,
            baseURL: URL(string: "http://127.0.0.1:49152")!,
            canonicalHost: "127.0.0.1:49152",
            tokenRelativePath: try paths.tokenRelativePath(daemonBootID: bootID),
            createdAt: now,
            readyAt: now
        )
        try store.write(oldProtocol)

        let mismatchError = #expect(throws: TrailError.self) {
            _ = try ForeignWatchStreamRelay.resolveEndpoint(
                holderDataHome: holderHome,
                processIdentityReader: StubIdentityReader(lookupResult: .running(identity)),
                currentPID: 1
            )
        }
        #expect(mismatchError?.code == .protocolMismatch)
        #expect(mismatchError?.retryable == false)

        // Matching PID + protocol + 0600 token resolves cleanly.
        try store.write(deadRegistry)
        let endpoint = try ForeignWatchStreamRelay.resolveEndpoint(
            holderDataHome: holderHome,
            processIdentityReader: StubIdentityReader(lookupResult: .running(identity)),
            currentPID: 1
        )
        #expect(endpoint.baseURL == URL(string: "http://127.0.0.1:49152")!)
        #expect(endpoint.token == "secret-token")
        #expect(endpoint.protocolVersion == .current)
    }

    @Test("A holder endpoint off this Mac is refused before the token is sent")
    func nonLoopbackEndpointIsRefused() async throws {
        let endpoint = ForeignWatchStreamRelay.Endpoint(
            baseURL: URL(string: "http://192.0.2.10:49152")!,
            token: "secret-token",
            protocolVersion: .current
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "example")
        let error = await #expect(throws: TrailError.self) {
            _ = try await ForeignWatchStreamRelay.open(endpoint: endpoint, deviceID: deviceID)
        }
        #expect(error?.code == .daemonUnavailable)
        #expect(error?.retryable == false)
        #expect(error?.details.first { $0.key == "reason" }?.value == "holder_not_loopback")
    }
}

private struct StubIdentityReader: DaemonProcessIdentityReading {
    let lookupResult: DaemonProcessIdentityLookup

    func lookup(processID _: Int32) throws -> DaemonProcessIdentityLookup {
        lookupResult
    }
}
