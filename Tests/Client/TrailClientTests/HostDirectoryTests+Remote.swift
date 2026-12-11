// Paired Macs (remote access) need the Security framework: Apple platforms only.
#if canImport(Security)
    import Foundation
    import Testing
    @testable import TrailClient

    extension HostDirectoryTests {
        @Test("A successful address moves to the front and persists")
        func addressesReorder() async throws {
            let directory = HostDirectory(store: InMemoryHostStore())
            try await directory.add(record("a", name: "Studio", addresses: ["10.0.0.1", "10.0.0.2", "studio.local"]))
            try await directory.noteReached(address: "studio.local", id: "a")
            #expect(try await directory.pairedRecords().first?.addresses == ["studio.local", "10.0.0.1", "10.0.0.2"])
            let candidates = try await directory.candidates(id: "a")
            #expect(candidates.count == 3)
            if case let .remote(endpoint) = candidates[0].kind {
                #expect(endpoint.host == "studio.local")
                #expect(endpoint.authorityFingerprint == "aba")
                #expect(endpoint.port == 7777)
            } else {
                Issue.record("Expected a remote host.")
            }
            // Reaching the first address again changes nothing.
            try await directory.noteReached(address: "studio.local", id: "a")
            #expect(try await directory.pairedRecords().first?.addresses.first == "studio.local")
        }

        @Test("Rediscovery promotes the authenticated route and publishes it with the full pin")
        func promotesVerifiedRoute() async throws {
            let original = rediscoverableRecord()
            let directory = HostDirectory(store: InMemoryHostStore(records: [original]))
            var changes = await directory.changes().makeAsyncIterator()
            _ = await changes.next()

            let sameRoute = try await directory.confirmRediscoveredAddress(
                "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789ABCDEF"
            ) { endpoint in
                #expect(endpoint.host == "172.20.10.2")
                #expect(endpoint.port == 7788)
                #expect(endpoint.authorityFingerprint == original.fingerprint)
                #expect(endpoint.authorityObservation == nil)
            }

            #expect(!sameRoute)
            let updated = try #require(await changes.next()?.first)
            guard case let .remote(endpoint) = updated.kind else {
                Issue.record("Expected a remote host.")
                return
            }
            #expect(endpoint.host == "172.20.10.2")
            #expect(endpoint.port == 7788)
            let saved = try #require(await directory.pairedRecords().first)
            #expect(saved.addresses == ["172.20.10.2", "10.0.0.1"])
            #expect(saved.clientID == original.clientID)
            #expect(saved.fingerprint == original.fingerprint)

            #expect(try await directory.confirmRediscoveredAddress(
                "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789abcdef", verify: { _ in }
            ))
        }

        @Test("Rediscovery keeps the old route when the TXT record or TLS verification fails")
        func keepsUnverifiedRoute() async throws {
            struct AuthenticationFailed: Error {}
            let original = rediscoverableRecord()
            let directory = HostDirectory(store: InMemoryHostStore(records: [original]))

            for prefix in [nil, "", "0123", "f123456789abcdef"] {
                _ = try await directory.confirmRediscoveredAddress(
                    "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: prefix
                ) { _ in Issue.record("An unmatched announcement must not reach TLS.") }
            }
            await #expect(throws: AuthenticationFailed.self) {
                try await directory.confirmRediscoveredAddress(
                    "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789abcdef"
                ) { _ in throw AuthenticationFailed() }
            }
            #expect(try await directory.pairedRecords() == [original])
        }

        @Test("A rediscovery in flight leaves a replacement pairing intact")
        func keepsReplacementPairing() async throws {
            let original = rediscoverableRecord()
            let replacement = PairedHostRecord(
                daemonID: original.id, name: original.name, addresses: ["192.168.1.9"], port: original.port,
                fingerprint: original.fingerprint, clientID: "replacement-client"
            )
            let directory = HostDirectory(store: InMemoryHostStore(records: [original]))

            _ = try await directory.confirmRediscoveredAddress(
                "172.20.10.2", port: 7788, id: original.id, fingerprintPrefix: "0123456789abcdef"
            ) { _ in try await directory.add(replacement) }

            #expect(try await directory.pairedRecords() == [replacement])
        }
    }
#endif
