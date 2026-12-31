#if canImport(Security)
import Foundation
import Synchronization
import Testing
@testable import TrailClient

@Suite("Remote daemon lifecycle")
struct RemoteDaemonLifecycleTests {
    private static let old = TrailProtocolVersion.minimum
    private static let beforeCodeEntry = TrailProtocolVersion(major: 0, minor: 11)
    private static let current = TrailProtocolVersion.current

    @Test("A Mac of this version is asked once")
    func sameVersion() async throws {
        let mac = FakeMac(speaks: Self.current ... Self.current)
        let lifecycle = mac.lifecycle()
        #expect(try await lifecycle.ensure().endpoint.protocolVersion == Self.current)
        #expect(mac.asked == [Self.current])
    }

    @Test("A paired device connects in the older Mac's version", arguments: [old, beforeCodeEntry])
    func olderMac(version: TrailProtocolVersion) async throws {
        let mac = FakeMac(speaks: version ... version)
        let state = try await mac.lifecycle().ensure()
        #expect(state.endpoint.protocolVersion == version)
        #expect(state.registry.protocolVersion == version)
        #expect(state.endpoint.daemonBootID == "boot")
        #expect(mac.asked == [Self.current, version])
    }

    @Test("A Mac outside the range this client speaks stays a protocol mismatch", arguments: [
        TrailProtocolVersion(major: 0, minor: TrailProtocolVersion.minimum.minor - 1),
        TrailProtocolVersion(major: 0, minor: TrailProtocolVersion.current.minor + 1),
    ])
    func outOfRange(version: TrailProtocolVersion) async {
        let mac = FakeMac(speaks: version ... version)
        let error = await #expect(throws: TrailClientError.self) { _ = try await mac.lifecycle().ensure() }
        #expect(error?.code == .protocolMismatch)
        #expect(mac.asked == [Self.current])
    }

    @Test("An older Mac that forgot this device reads as unauthenticated, not as another version")
    func revokedByOlderMac() async {
        let mac = FakeMac(speaks: Self.old ... Self.old, revoked: true)
        let error = await #expect(throws: TrailClientError.self) { _ = try await mac.lifecycle().ensure() }
        #expect(error?.code == .unauthenticated)
    }

    @Test("A Mac updated while connected is asked again and spoken to in its new version")
    func macUpdated() async throws {
        let mac = FakeMac(speaks: Self.old ... Self.old)
        let lifecycle = mac.lifecycle()
        let before = try await lifecycle.ensure().endpoint
        mac.update(to: Self.current ... Self.current)
        #expect(try await lifecycle.renegotiated(from: before)?.endpoint.protocolVersion == Self.current)
        #expect(try await lifecycle.ensure().endpoint.protocolVersion == Self.current)
    }

    @Test("A refusal from a Mac that still speaks the same version changes nothing")
    func sameVersionIsNotRenegotiated() async throws {
        let lifecycle = FakeMac(speaks: Self.current ... Self.current).lifecycle()
        let endpoint = try await lifecycle.ensure().endpoint
        #expect(try await lifecycle.renegotiated(from: endpoint) == nil)
    }

    @Test("QR and link pairing keep the older Mac's version", arguments: [old, beforeCodeEntry])
    func pairingWithOlderMac(version: TrailProtocolVersion) async throws {
        let mac = FakeMac(speaks: version ... version)
        let lifecycle = mac.lifecycle()
        for _ in 0 ..< 2 {
            let negotiated = try await lifecycle.pairing { try mac.answer($0); return $0.protocolVersion }
            #expect(negotiated == version)
        }
        #expect(mac.asked == [Self.current, version, version])
    }

    @Test("Nearby pairing never reuses a QR or link downgrade or retries", arguments: [old, beforeCodeEntry])
    func nearbyDoesNotRetry(version: TrailProtocolVersion) async throws {
        let mac = FakeMac(speaks: version ... version)
        let lifecycle = mac.lifecycle()
        try await lifecycle.pairing { try mac.answer($0) }
        let failure = await #expect(throws: TrailClientError.self) {
            try await lifecycle.pairing(nearby: true) { try mac.answer($0) }
        }
        #expect(failure?.code == .protocolMismatch)
        #expect(mac.asked == [Self.current, version, Self.current])
    }
}

/// Another Mac's daemon as the client sees it: it refuses a version it does not speak in its own,
/// before it looks at anything else.
private final class FakeMac: Sendable {
    private struct State {
        var speaks: ClosedRange<TrailProtocolVersion>
        var asked: [TrailProtocolVersion] = []
    }

    private let state: Mutex<State>
    private let revoked: Bool

    init(speaks: ClosedRange<TrailProtocolVersion>, revoked: Bool = false) {
        state = Mutex(State(speaks: speaks))
        self.revoked = revoked
    }

    var asked: [TrailProtocolVersion] { state.withLock { $0.asked } }

    func update(to speaks: ClosedRange<TrailProtocolVersion>) { state.withLock { $0.speaks = speaks } }

    func answer(_ endpoint: DaemonEndpoint) throws {
        let speaks = state.withLock {
            $0.asked.append(endpoint.protocolVersion)
            return $0.speaks
        }
        guard speaks.contains(endpoint.protocolVersion) else {
            throw TrailClientError(code: .protocolMismatch, message: "refused", details: [
                .init(key: "requested", value: endpoint.protocolVersion.description),
                .init(key: "received", value: speaks.upperBound.description),
            ])
        }
        if revoked { throw TrailClientError(code: .unauthenticated, message: "forgotten") }
    }

    func lifecycle() -> RemoteDaemonLifecycle {
        RemoteDaemonLifecycle(
            remote: TrailRemoteEndpoint(host: "192.0.2.7", port: 7411, authorityFingerprint: "ab", clientIdentity: nil),
            health: { endpoint in
                try self.answer(endpoint)
                return DaemonHealth(
                    daemonBootID: "boot",
                    adapters: [],
                    metadata: ResponseMetadata(protocolVersion: endpoint.protocolVersion, correlationID: "c")
                )
            }
        )
    }
}
#endif
