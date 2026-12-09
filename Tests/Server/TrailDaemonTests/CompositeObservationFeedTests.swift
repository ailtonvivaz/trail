import Foundation
import Testing
@testable import TrailDaemon

@Suite("Composite observation feed")
struct CompositeObservationFeedTests {
    @Test("emits the whole object, keys sorted, once every part has a value, then on each change")
    func composesParts() throws {
        let parts = CompositeObservationParts(names: ["protectedScreen", "biometricPrompt"])
        #expect(parts.record(Data(#"{"state":"available"}"#.utf8), for: "protectedScreen") == nil)
        let first = try #require(parts.record(Data(#"{"a":1}"#.utf8), for: "biometricPrompt"))
        #expect(String(decoding: first, as: UTF8.self)
            == #"{"biometricPrompt":{"a":1},"protectedScreen":{"state":"available"}}"#)
        let second = try #require(parts.record(Data(#"{"a":2}"#.utf8), for: "biometricPrompt"))
        let object = try #require(try JSONSerialization.jsonObject(with: second) as? [String: Any])
        #expect((object["biometricPrompt"] as? [String: Any])?["a"] as? Int == 2)
        #expect(object.keys.sorted() == ["biometricPrompt", "protectedScreen"])
    }
}
