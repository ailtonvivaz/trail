import Foundation
import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("Nearby pairing wire")
struct TrailNearbyPairingWireTests {
    typealias Outcome = Components.Schemas.RemotePairingOutcome
    private static let proof = "proof-v1"

    @Test("The computer must agree to both the protocol and the proof of the code", arguments: [
        (TrailProtocolVersion.current, nil),
        (.current, "another-proof"),
        (.init(major: 0, minor: 11), "proof-v1"),
    ] as [(TrailProtocolVersion, String?)])
    func incompatibleTicket(version: TrailProtocolVersion, support: String?) async {
        let api = NearbyAPI(ticketVersion: version, support: support)
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await CoreOpenAPIWire(api: api).submitNearbyPairing(
                deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1]), codeProof: Self.proof
            )
        }
        #expect(failure?.details == [.init(key: "reason", value: "pairing_nearby_unsupported")])
        #expect(await api.submission == Components.Schemas.RemoteNearbyPairingSubmission(
            deviceName: "Tablet", deviceModel: "iPad", signingRequest: "AQ==", codeProof: Self.proof
        ))
    }

    @Test("A current ticket with the same proof starts nearby pairing")
    func compatibleTicket() async throws {
        let ticket = try await CoreOpenAPIWire(api: NearbyAPI()).submitNearbyPairing(
            deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1]), codeProof: Self.proof
        )
        #expect(ticket == TrailNearbyPairingTicket(
            requestID: "r", daemonID: "d", macName: "Mac", expiresAt: Date(timeIntervalSinceReferenceDate: 1)
        ))
    }

    @Test("Cancelling while the computer answers still returns the ticket that closes the request")
    func cancelledSubmission() async throws {
        let (started, reachedComputer) = AsyncStream.makeStream(of: Void.self)
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let api = NearbyAPI(beforeTicket: {
            reachedComputer.finish()
            for await _ in answers {}
            try Task.checkCancellation()
        })
        let client = TrailClient(
            configuration: TrailClientConfiguration(dataDirectory: FileManager.default.temporaryDirectory),
            clientKind: .remote,
            clientInstanceID: "client-1",
            lifecycle: RemoteDaemonLifecycle(remote: .trustingAuthorityOnFirstUse(
                host: "192.0.2.1", port: 1, observation: TrailRemoteAuthorityObservation()
            )),
            coreWireFactory: NearbyWireFactory(api: api),
            sessionHoldOpener: SystemTrailClientSessionHoldOpener()
        )
        let submission = Task {
            try await client.submitNearbyPairing(
                deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1]), codeProof: Self.proof
            )
        }
        for await _ in started {}
        submission.cancel()
        answer.finish()
        #expect(try await submission.value.requestID == "r")
    }

    @Test("A client speaking 0.11 never sends a nearby submission")
    func olderSubmission() async {
        let api = NearbyAPI()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .init(major: 0, minor: 11))
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await wire.submitNearbyPairing(
                deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1]), codeProof: Self.proof
            )
        }
        #expect(failure?.details == [.init(key: "reason", value: "pairing_nearby_unsupported")])
        #expect(await api.submission == nil)
    }

    @Test("A previous protocol never receives a proof", arguments: [10, 11] as [UInt16])
    func olderProtocol(minor: UInt16) async {
        let api = NearbyAPI()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .init(major: 0, minor: minor))
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await wire.updateNearbyPairing(requestID: "r", operation: .begin(message: Data([1])))
        }
        #expect(failure?.code == .protocolMismatch)
        #expect(await api.updates == [])
    }

    @Test("The start of an attempt returns the computer's proof and grants nothing")
    func begin() async throws {
        let api = NearbyAPI(outcome: .init(
            requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
            attempt: 2, proof: "Bwg=", metadata: NearbyAPI.metadata
        ))
        let result = try await CoreOpenAPIWire(api: api).updateNearbyPairing(
            requestID: "r", operation: .begin(message: Data([1]))
        )
        #expect(result == .init(
            requestID: "r", state: .pending, clientID: nil, certificateDER: nil,
            codeVerified: false, attempt: .init(number: 2, proof: Data([7, 8]))
        ))
        #expect(await api.updates == [.init(requestId: "r", operation: .begin, proof: "AQ==")])
    }

    @Test("The device's proof and a rejection name their attempt")
    func finishAndReject() async throws {
        let api = NearbyAPI(outcome: .init(
            requestId: "r", state: .pending, shown: true, codeVerified: true, attemptsExhausted: false,
            metadata: NearbyAPI.metadata
        ))
        let wire = CoreOpenAPIWire(api: api)
        for operation in [TrailNearbyPairingOperation.finish(attempt: 2, proof: Data([1])), .reject(attempt: 3)] {
            let result = try await wire.updateNearbyPairing(requestID: "r", operation: operation)
            #expect(result == .init(
                requestID: "r", state: .pending, clientID: nil, certificateDER: nil, codeVerified: true
            ))
        }
        #expect(await api.updates == [
            .init(requestId: "r", operation: .finish, proof: "AQ==", attempt: 2),
            .init(requestId: "r", operation: .reject, attempt: 3),
        ])
    }

    @Test("A wait, a status check and a cancellation carry no proof")
    func followRequest() async throws {
        let api = NearbyAPI(outcome: .init(
            requestId: "r", state: .refused, shown: true, codeVerified: false,
            attemptsExhausted: true, metadata: NearbyAPI.metadata
        ))
        let wire = CoreOpenAPIWire(api: api)
        for operation in [TrailNearbyPairingOperation.wait(shown: true, verified: false), .status, .cancel] {
            let result = try await wire.updateNearbyPairing(requestID: "r", operation: operation)
            #expect(result == .init(
                requestID: "r", state: .refused, clientID: nil, certificateDER: nil,
                codeVerified: false, attemptsExhausted: true
            ))
        }
        #expect(await api.updates == [
            .init(requestId: "r", operation: .wait, afterShown: true, afterVerified: false),
            .init(requestId: "r", operation: .status),
            .init(requestId: "r", operation: .cancel),
        ])
    }

    @Test("An uncertain approval is read back with its certificate")
    func allowed() async throws {
        let api = NearbyAPI(outcome: .init(
            requestId: "r", state: .allowed, shown: true, clientId: "client", certificate: "AQ==",
            codeVerified: true, attemptsExhausted: false, metadata: NearbyAPI.metadata
        ))
        let result = try await CoreOpenAPIWire(api: api).updateNearbyPairing(requestID: "r", operation: .cancel)
        #expect(result == .init(
            requestID: "r", state: .allowed, clientID: "client", certificateDER: Data([1]),
            codeVerified: true
        ))
    }

    @Test("Incomplete, inconsistent and unrelated responses fail closed", arguments: [
        Outcome(requestId: "other", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, codeVerified: false, attemptsExhausted: false,
                metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, attemptsExhausted: false, metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                attempt: 1, proof: "AQ==", metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .allowed, shown: true, clientId: "c", certificate: "AQ==",
                codeVerified: false, attemptsExhausted: false, metadata: NearbyAPI.metadata),
    ])
    func inconsistentResponse(body: Outcome) async {
        let wire = CoreOpenAPIWire(api: NearbyAPI(outcome: body))
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await wire.updateNearbyPairing(requestID: "r", operation: .status)
        }
        #expect(failure?.code == .protocolMismatch)
    }

    @Test("The answer to a begin needs an attempt and a proof, for a pending request", arguments: [
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                attempt: 1, metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                attempt: 0, proof: "AQ==", metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                attempt: 1, proof: "not base64", metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: true, attemptsExhausted: false,
                attempt: 1, proof: "AQ==", metadata: NearbyAPI.metadata),
    ])
    func incompleteAnswer(body: Outcome) async {
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await CoreOpenAPIWire(api: NearbyAPI(outcome: body)).updateNearbyPairing(
                requestID: "r", operation: .begin(message: Data([1]))
            )
        }
        #expect(failure?.code == .protocolMismatch)
    }

    @Test("A mismatch keeps only the reason and drops echoed input")
    func redactedError() async {
        let operation = TrailNearbyPairingOperation.finish(attempt: 1, proof: Data([1]))
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await CoreOpenAPIWire(api: NearbyAPI()).updateNearbyPairing(requestID: "r", operation: operation)
        }
        #expect(failure == TrailClientError(
            code: .forbidden,
            message: "The nearby pairing request could not be updated.",
            details: [.init(key: "reason", value: "pairing_code_mismatch")]
        ))
    }

    @Test("Encoding a nearby approver's status leaves its code behind")
    func redactedRequest() throws {
        let request = TrailRemotePairingRequest(
            requestID: "r", deviceName: "Tablet", deviceModel: "iPad", confirmationCode: "012345",
            requestedAt: Date(timeIntervalSinceReferenceDate: 0), kind: .nearby
        )
        let encoded = try JSONEncoder().encode(request)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("012345"))
        #expect(!String(reflecting: request).contains("012345"))
    }

    @Test("An older link outcome has no nearby verification state")
    func linkOutcome() throws {
        let input = Data(#"{"requestID":"r","state":"pending","shown":true}"#.utf8)
        let outcome = try JSONDecoder().decode(TrailRemotePairingOutcome.self, from: input)
        #expect(outcome == .init(requestID: "r", state: .pending, clientID: nil, certificateDER: nil))
    }
}

private struct NearbyWireFactory: TrailClientCoreWireFactory {
    let api: NearbyAPI

    func makeCoreClient(for _: DaemonEndpoint) -> any TrailClientCoreWire { CoreOpenAPIWire(api: api) }
}

private actor NearbyAPI: TrailCoreAPI.APIProtocol {
    private let ticketVersion: TrailProtocolVersion
    private let support: String?
    private let outcome: Components.Schemas.RemotePairingOutcome?
    private let beforeTicket: @Sendable () async throws -> Void
    private(set) var submission: Components.Schemas.RemoteNearbyPairingSubmission?
    private(set) var updates: [Components.Schemas.RemoteNearbyPairingUpdate] = []

    init(
        ticketVersion: TrailProtocolVersion = .current,
        support: String? = "proof-v1",
        outcome: Components.Schemas.RemotePairingOutcome? = nil,
        beforeTicket: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.ticketVersion = ticketVersion
        self.support = support
        self.outcome = outcome
        self.beforeTicket = beforeTicket
    }

    static var metadata: Components.Schemas.ResponseMetadata {
        metadata(for: .current)
    }

    private static func metadata(for version: TrailProtocolVersion) -> Components.Schemas.ResponseMetadata {
        .init(
            protocolVersion: .init(major: Int(version.major), minor: Int(version.minor)),
            correlationId: "corr-nearby"
        )
    }

    func submitNearbyPairing(
        _ input: Operations.SubmitNearbyPairing.Input
    ) async throws -> Operations.SubmitNearbyPairing.Output {
        switch input.body {
        case let .json(body): submission = body
        }
        try await beforeTicket()
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: ticketVersion.description),
            body: .json(.init(
                requestId: "r", daemonId: "d", macName: "Mac",
                expiresAt: Date(timeIntervalSinceReferenceDate: 1), codeProof: support,
                metadata: Self.metadata(for: ticketVersion)
            ))
        ))
    }

    func updateNearbyPairing(
        _ input: Operations.UpdateNearbyPairing.Input
    ) async throws -> Operations.UpdateNearbyPairing.Output {
        switch input.body {
        case let .json(body): updates.append(body)
        }
        guard let outcome else {
            return .default(statusCode: 403, .init(
                headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
                body: .json(.init(ok: false, error: .init(
                    code: .forbidden, message: "012345", retryable: true, correlationId: "012345",
                    details: [.init(key: "reason", value: "pairing_code_mismatch"), .init(key: "code", value: "012345")],
                    causes: []
                )))
            ))
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(outcome)
        ))
    }
}
