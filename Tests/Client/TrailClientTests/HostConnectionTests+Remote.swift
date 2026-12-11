// Paired Macs (remote access) need the Security framework: Apple platforms only.
#if canImport(Security)
    import Foundation
    import Testing
    @testable import TrailClient

    extension HostConnectionTests {
        @Test("A remote host builds the pinned-TLS client with the fingerprint and identity it was given")
        func remoteHostUsesPinnedEndpoint() {
            let endpoint = TrailRemoteEndpoint(
                host: "192.168.0.7", port: 7777, authorityFingerprint: "ABCDEF", clientIdentity: nil
            )
            let host = TrailHost.remote(id: "mac-b", name: "Mac B", endpoint: endpoint)
            let client = HostConnection.makeClient(for: host, clientKind: .desktop, clientInstanceID: "c1")
            #expect(client.remoteEndpoint == endpoint)
            #expect(client.remoteEndpoint?.authorityFingerprint == "abcdef")
            #expect(client.clientInstanceID == "c1")
            #expect(HostConnection.makeClient(for: .local(name: "Mac"), clientKind: .desktop, clientInstanceID: "c2")
                .remoteEndpoint == nil)
        }

        @Test("A paired Mac that answers unauthenticated while connecting has revoked this device: terminal")
        func revokedWhileConnecting() async throws {
            let transport = ScriptedTransport(ensures: [.fail(TrailClientError(code: .unauthenticated, message: "no"))])
            let connection = makeConnection(transport, host: Self.pairedMac)
            await connection.start()
            try await waitFor(.revoked, on: connection)
            #expect(await transport.ensureCount == 1)
        }

        @Test("A paired Mac that answers unauthenticated on the live link stops everything")
        func revokedOnLiveLink() async throws {
            let transport = ScriptedTransport(
                ensures: [.version(current)],
                liveness: [.live, .stale(TrailClientError(code: .unauthenticated, message: "revoked"))]
            )
            let connection = makeConnection(transport, host: Self.pairedMac)
            await connection.start()
            try await waitFor(.revoked, on: connection)
            try await Task.sleep(for: .milliseconds(50))
            #expect(await transport.ensureCount == 1)
            #expect(await connection.state == .revoked)
        }

        @Test("reconnect leaves a terminal state and tries again")
        func reconnectAfterTerminal() async throws {
            let transport = ScriptedTransport(ensures: [
                .fail(TrailClientError(code: .unauthenticated, message: "no")), .version(current),
            ])
            let connection = makeConnection(transport, host: Self.pairedMac)
            await connection.start()
            try await waitFor(.revoked, on: connection)
            await connection.reconnect()
            try await waitFor(.connected(protocolVersion: current), on: connection)
            await connection.stop()
        }

        static let pairedMac = TrailHost.remote(
            id: "daemon-remote",
            name: "Other Mac",
            endpoint: TrailRemoteEndpoint(host: "192.168.0.7", port: 7321, authorityFingerprint: "abcdef", clientIdentity: nil)
        )
    }
#endif
