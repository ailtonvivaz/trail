import Foundation
import Testing

@testable import TrailIOSDevice

@Suite("Remote AX client", .timeLimit(.minutes(1)))
struct RemoteAXClientTests {
    /// First recorded answer of a given request type, as the wire bytes the phone sent.
    private static func recordedAnswer(type: AXPRequestType) throws -> Data {
        let fixture = try RemoteAXFixture("settings-accessibility")
        for entry in fixture.entries(direction: "rx") {
            var decoder = DTXStreamDecoder()
            let bytes = try fixture.bytes(entry)
            guard let message = try decoder.feed(bytes).first, message.selector == "processDataFromRemoteDevice:",
                let argument = message.arguments.first, let response = AXPCodec.decodeRemotePayload(argument),
                response.requestType == type.rawValue, response.notification == 0,
                response.result.value(forStringKey: "treeDump") == nil
            else { continue }
            return bytes
        }
        throw FixtureError.missing
    }

    private static func recordedPush() throws -> Data {
        let fixture = try RemoteAXFixture("settings-accessibility")
        for entry in fixture.entries(direction: "rx") {
            var decoder = DTXStreamDecoder()
            let bytes = try fixture.bytes(entry)
            guard let message = try decoder.feed(bytes).first, message.selector == "processDataFromRemoteDevice:",
                let argument = message.arguments.first, let response = AXPCodec.decodeRemotePayload(argument),
                response.result.value(forStringKey: "treeDump") != nil
            else { continue }
            return bytes
        }
        throw FixtureError.missing
    }

    enum FixtureError: Error { case missing }

    private static func transport(answering type: AXPRequestType?) throws -> FakeByteTransport {
        let answer = try type.map(recordedAnswer)
        return FakeByteTransport { message in
            if let reply = RemoteAXScripts.handshake(message) { return reply }
            if message.selector == "processDataFromHost:", let answer { return [answer] }
            return []
        }
    }

    @Test("Handshake answers hostAPIVersion with 7 and turns accessibility on")
    func handshake() async throws {
        let transport = try Self.transport(answering: nil)
        let client = try await RemoteAXClient.open(transport: transport)
        #expect(await client.deviceAPIVersion == 26)
        #expect(transport.selectors.prefix(3) == [
            "_notifyOfPublishedCapabilities:", "deviceAPIVersion", "clientNeedsAccessibility:",
        ])
        let result = transport.written.first { $0.kind == DTXMessage.result }
        #expect(result?.identifier == 100)
        if let payload = result?.payload { #expect(try KeyedArchive.decode(payload) == .integer(7)) }
        await client.close()
    }

    @Test("Handshake fails when the phone stays silent")
    func handshakeSilence() async {
        let transport = FakeByteTransport()
        await #expect(throws: RemoteAXError.self) {
            try await RemoteAXClient.open(transport: transport, handshakeTimeout: .milliseconds(100))
        }
        #expect(transport.isClosed)
    }

    @Test("A request is matched to its answer by type")
    func requestAnswered() async throws {
        let client = try await RemoteAXClient.open(transport: Self.transport(answering: .attributes))
        let object = AXPTranslationObject(pid: 1, objectID: 2, isApplicationElement: false)
        let response = try await client.request(.attributes(of: object))
        #expect(response.requestType == AXPRequestType.attributes.rawValue)
        await client.close()
    }

    @Test("Requests are serial")
    func requestsSerial() async throws {
        let client = try await RemoteAXClient.open(transport: Self.transport(answering: .attributes))
        let object = AXPTranslationObject(pid: 1, objectID: 2, isApplicationElement: false)
        let responses = try await withThrowingTaskGroup(of: AXPTranslatorResponse.self) { group in
            for _ in 0..<4 { group.addTask { try await client.request(.attributes(of: object)) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(responses.count == 4)
        await client.close()
    }

    @Test("A silent phone times out and poisons the client")
    func timeout() async throws {
        let transport = try Self.transport(answering: nil)
        let client = try await RemoteAXClient.open(transport: transport, requestTimeout: .milliseconds(100))
        let object = AXPTranslationObject(pid: 1, objectID: 2, isApplicationElement: false)
        await #expect(throws: RemoteAXError.timeout(requestType: AXPRequestType.attributes.rawValue)) {
            try await client.request(.attributes(of: object))
        }
        await #expect(throws: RemoteAXError.self) { try await client.request(.attributes(of: object)) }
        #expect(transport.isClosed)
        #expect(await client.isUsable == false)
    }

    @Test("A push is a signal without content")
    func push() async throws {
        let transport = try Self.transport(answering: nil)
        let client = try await RemoteAXClient.open(transport: transport)
        var iterator = client.pushes.makeAsyncIterator()
        transport.push(try Self.recordedPush())
        #expect(await iterator.next() != nil)
        await client.close()
    }

    @Test("The peer closing fails the request in flight")
    func peerCloses() async throws {
        let transport = try Self.transport(answering: nil)
        let client = try await RemoteAXClient.open(transport: transport, requestTimeout: .seconds(5))
        let object = AXPTranslationObject(pid: 1, objectID: 2, isApplicationElement: false)
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            transport.endFromPeer()
        }
        await #expect(throws: RemoteAXError.closed("peer closed")) { try await client.request(.attributes(of: object)) }
    }

    @Test("Closing tells the phone accessibility is no longer needed")
    func closeNotifies() async throws {
        let transport = try Self.transport(answering: nil)
        let client = try await RemoteAXClient.open(transport: transport)
        await client.close()
        await client.close()
        #expect(transport.selectors.filter { $0 == "clientNeedsAccessibility:" }.count == 2)
        let last = transport.written.last
        if let argument = last?.arguments.first { #expect(try KeyedArchive.decode(argument) == .bool(false)) }
        #expect(transport.isClosed)
    }
}
