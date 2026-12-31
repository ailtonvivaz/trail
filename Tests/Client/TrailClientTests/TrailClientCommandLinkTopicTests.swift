import Foundation
import Testing
@testable import TrailClient

@Suite("commandLink observation topic (client)")
struct TrailClientCommandLinkTopicTests {
    @Test("A state message decodes into the command link state")
    func decodesValue() throws {
        let message = Data("""
        {"type":"observe.state","topic":"commandLink","revision":3,"value":{
          "location":"/Users/me/.local/bin/trail","state":"points_to_another_trail",
          "target":"/Applications/Trail.app/Contents/MacOS/trail","targetExists":false,
          "targetVersion":"1.4.0","channel":"app"}}
        """.utf8)
        let topic = TrailObservationTopic<CommandLinkState>.commandLink
        #expect(topic.name == "commandLink")
        #expect(topic.deviceID == nil)
        let state = try topic.decode(message, .value)
        #expect(state.state == .pointsToAnotherTrail)
        #expect(state.targetExists == false)
        #expect(state.targetVersion == "1.4.0")
        #expect(state.channel == .app)
        #expect(state.message == nil)
    }

    @Test("An absent link carries no target")
    func absentLink() throws {
        let message = Data(#"{"value":{"state":"absent","channel":"standalone"}}"#.utf8)
        let state = try TrailObservationTopic<CommandLinkState>.commandLink.decode(message, .value)
        #expect(state.state == .absent)
        #expect(state.target == nil)
        #expect(state.location == nil)
    }

    @Test("A payload that is not a command link state is a protocol mismatch")
    func malformed() {
        let message = Data(#"{"value":{"state":42}}"#.utf8)
        #expect(throws: TrailClientError.self) {
            _ = try TrailObservationTopic<CommandLinkState>.commandLink.decode(message, .value)
        }
    }

    @Test("The client speaks protocol 0.12")
    func protocolVersion() {
        #expect(TrailProtocolVersion.current == TrailProtocolVersion(major: 0, minor: 12))
    }
}
