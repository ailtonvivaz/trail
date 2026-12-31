import Foundation
import Testing

@testable import TrailClient

@Suite("Local remote access observation")
struct TrailRemoteAccessObservationTests {
    @Test("A verified request carries no code and only the local approval is left")
    func decodesVerification() throws {
        let topic = TrailObservationTopic<TrailRemoteAccessStatus>.remoteAccess
        #expect(topic.name == "remoteAccess")
        #expect(topic.deviceID == nil)
        #expect(topic.parameters == [:])
        let status = try topic.decode(message(), .value)
        #expect(status.pairingSession == nil)
        #expect(
            status.pendingRequests == [
                TrailRemotePairingRequest(
                    requestID: "req", deviceName: "iPhone", deviceModel: "iPhone18,1", confirmationCode: "",
                    requestedAt: Date(timeIntervalSinceReferenceDate: 15), kind: .nearby, shown: true,
                    codeVerified: true
                )
            ])
    }

    @Test("An observation cannot supply a pairing code or a pairing URL")
    func rejectsSecrets() {
        let topic = TrailObservationTopic<TrailRemoteAccessStatus>.remoteAccess
        for data in [message(code: "012345"), message(session: true)] {
            #expect(throws: TrailObservationDecoding.error("remoteAccess")) {
                _ = try topic.decode(data, .value)
            }
        }
    }

    private func message(code: String = "", session: Bool = false) -> Data {
        let window = session ? #""pairingSession":{"sessionId":"pair","expiresAt":30,"pairingURL":"example"},"# : ""
        let json = """
            {"value":{
                "enabled":true,"port":7411,"addresses":[],"daemonId":"example","fingerprint":"example","clients":[],
                \(window)
                "pendingRequests":[{
                    "requestId":"req","deviceName":"iPhone","deviceModel":"iPhone18,1","requestedAt":15,
                    "kind":"nearby","shown":true,"codeVerified":true,"confirmationCode":"\(code)"
                }],
                "metadata":{"protocolVersion":{"major":0,"minor":11},"correlationId":"observation"}
            }}
            """
        return Data(json.utf8)
    }
}
