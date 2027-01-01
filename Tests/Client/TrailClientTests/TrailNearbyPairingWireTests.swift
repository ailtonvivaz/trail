import Foundation
import Testing
import TrailCoreAPI
@testable import TrailClient

@Suite("Nearby pairing wire")
struct TrailNearbyPairingWireTests {
    typealias Outcome = Components.Schemas.RemotePairingOutcome
    private static let nonce = Data(repeating: 7, count: 32)

    @Test("The computer must agree to both the protocol and code entry", arguments: [
        (TrailProtocolVersion.current, nil),
        (.current, false),
        (.init(major: 0, minor: 11), true),
    ] as [(TrailProtocolVersion, Bool?)])
    func incompatibleTicket(version: TrailProtocolVersion, support: Bool?) async {
        let api = NearbyAPI(ticketVersion: version, support: support)
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await CoreOpenAPIWire(api: api).submitNearbyPairing(
                deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1])
            )
        }
        #expect(failure?.details == [.init(key: "reason", value: "pairing_nearby_unsupported")])
        #expect(await api.submission == Components.Schemas.RemoteNearbyPairingSubmission(
            deviceName: "Tablet", deviceModel: "iPad", signingRequest: "AQ==", codeEntry: true
        ))
    }

    @Test("A current ticket with explicit code entry starts nearby pairing")
    func compatibleTicket() async throws {
        let ticket = try await CoreOpenAPIWire(api: NearbyAPI()).submitNearbyPairing(
            deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1])
        )
        #expect(ticket == TrailNearbyPairingTicket(
            requestID: "r", daemonID: "d", macName: "Mac", commitment: Data(repeating: 1, count: 32),
            expiresAt: Date(timeIntervalSinceReferenceDate: 1)
        ))
    }

    @Test("A comparison-only reveal is refused before entry")
    func earlyNonce() async {
        let failure = await #expect(throws: TrailClientError.self) {
            try await CoreOpenAPIWire(api: NearbyAPI()).revealNearbyPairing(
                requestID: "r", deviceNonce: Self.nonce
            )
        }
        #expect(failure?.code == .protocolMismatch)
    }

    @Test("A client speaking 0.11 never sends a nearby submission")
    func olderSubmission() async {
        let api = NearbyAPI()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .init(major: 0, minor: 11))
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await wire.submitNearbyPairing(
                deviceName: "Tablet", deviceModel: "iPad", signingRequestDER: Data([1])
            )
        }
        #expect(failure?.details == [.init(key: "reason", value: "pairing_nearby_unsupported")])
        #expect(await api.submission == nil)
    }

    @Test("A previous protocol never receives a verification", arguments: [10, 11] as [UInt16])
    func olderProtocol(minor: UInt16) async {
        let api = NearbyAPI()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .init(major: 0, minor: minor))
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await wire.updateNearbyPairing(requestID: "r", operation: .verify("012345"))
        }
        #expect(failure?.code == .protocolMismatch)
        #expect(await api.updates == [])
    }

    @Test("Only six ASCII digits are submitted", arguments: ["", "12345", "1234567", "123a56", "１２３４５６"])
    func malformedEntry(code: String) async {
        let api = NearbyAPI()
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await CoreOpenAPIWire(api: api).updateNearbyPairing(requestID: "r", operation: .verify(code))
        }
        #expect(failure?.code == .invalidArgument)
        #expect(await api.updates == [])
    }

    @Test("Verification keeps the leading zero and returns the nonce without granting access")
    func verifyOnce() async throws {
        let api = NearbyAPI(outcome: .init(
            requestId: "r", state: .pending, shown: true, codeVerified: true, attemptsExhausted: false,
            macNonce: Self.nonce.base64EncodedString(), metadata: NearbyAPI.metadata
        ))
        let result = try await CoreOpenAPIWire(api: api).updateNearbyPairing(requestID: "r", operation: .verify("012345"))
        #expect(result == .init(
            requestID: "r", state: .pending, clientID: nil, certificateDER: nil,
            codeVerified: true, macNonce: Self.nonce
        ))
        #expect(await api.updates == [.init(requestId: "r", operation: .verify, code: "012345")])
    }

    @Test("A wait, a status check and a cancellation never include an entry")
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
            codeVerified: true, attemptsExhausted: false, macNonce: Self.nonce.base64EncodedString(),
            metadata: NearbyAPI.metadata
        ))
        let result = try await CoreOpenAPIWire(api: api).updateNearbyPairing(requestID: "r", operation: .cancel)
        #expect(result == .init(
            requestID: "r", state: .allowed, clientID: "client", certificateDER: Data([1]),
            codeVerified: true, macNonce: Self.nonce
        ))
    }

    @Test("Incomplete, inconsistent and unrelated responses fail closed", arguments: [
        Outcome(requestId: "other", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, codeVerified: false, attemptsExhausted: false,
                metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, attemptsExhausted: false, metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: true, attemptsExhausted: false,
                macNonce: "AQ==", metadata: NearbyAPI.metadata),
        Outcome(requestId: "r", state: .pending, shown: true, codeVerified: false, attemptsExhausted: false,
                macNonce: "AQ==", metadata: NearbyAPI.metadata),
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

    @Test("A mismatch keeps only the reason and drops echoed input")
    func redactedError() async {
        let operation = TrailNearbyPairingOperation.verify("012345")
        let failure = await #expect(throws: TrailClientError.self) {
            _ = try await CoreOpenAPIWire(api: NearbyAPI()).updateNearbyPairing(requestID: "r", operation: operation)
        }
        #expect(failure == TrailClientError(
            code: .forbidden,
            message: "The nearby pairing request could not be updated.",
            details: [.init(key: "reason", value: "pairing_code_mismatch")]
        ))
        #expect(String(describing: operation) == "verify")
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

private actor NearbyAPI: TrailCoreAPI.APIProtocol {
    private let ticketVersion: TrailProtocolVersion
    private let support: Bool?
    private let outcome: Components.Schemas.RemotePairingOutcome?
    private(set) var submission: Components.Schemas.RemoteNearbyPairingSubmission?
    private(set) var updates: [Components.Schemas.RemoteNearbyPairingUpdate] = []

    init(
        ticketVersion: TrailProtocolVersion = .current,
        support: Bool? = true,
        outcome: Components.Schemas.RemotePairingOutcome? = nil
    ) {
        self.ticketVersion = ticketVersion
        self.support = support
        self.outcome = outcome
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
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: ticketVersion.description),
            body: .json(.init(
                requestId: "r", daemonId: "d", macName: "Mac",
                commitment: Data(repeating: 1, count: 32).base64EncodedString(),
                expiresAt: Date(timeIntervalSinceReferenceDate: 1), codeEntry: support,
                metadata: Self.metadata(for: ticketVersion)
            ))
        ))
    }

    func revealNearbyPairing(
        _ input: Operations.RevealNearbyPairing.Input
    ) async throws -> Operations.RevealNearbyPairing.Output {
        .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(macNonce: Data(repeating: 1, count: 32).base64EncodedString(), metadata: Self.metadata))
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
