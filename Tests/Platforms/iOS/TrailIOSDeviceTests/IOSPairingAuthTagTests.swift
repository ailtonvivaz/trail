import Foundation
import Testing
@testable import TrailIOSDevice

@Suite("IOSPairingAuthTag")
struct IOSPairingAuthTagTests {
    private let hostID = "8DA9C676-A19B-5D3C-44FD-8E3CF6B2BB6C"

    @Test("a real advertisement matches its pair record")
    func realVectorsMatch() {
        #expect(IOSPairingAuthTag.matches(
            hostID: hostID, identifier: "971DC496-F4A5-48D1-A648-7AFA0FD06B87", authTags: ["ElaUX91grE8="]
        ))
        #expect(IOSPairingAuthTag.matches(
            hostID: hostID, identifier: "94CD2416-573D-4925-AAAE-23F9DAE6E84F", authTags: ["8ue708GEkzY="]
        ))
    }

    @Test("an advertisement from another pairing does not match")
    func foreignTagDoesNotMatch() {
        #expect(!IOSPairingAuthTag.matches(
            hostID: hostID, identifier: "EA3391D0-0AF8-47C6-BF1E-E9004D532627", authTags: ["tlmyG/Hlqz8="]
        ))
    }

    @Test("one matching tag among several is enough")
    func oneOfManyMatches() {
        #expect(IOSPairingAuthTag.matches(
            hostID: hostID,
            identifier: "971DC496-F4A5-48D1-A648-7AFA0FD06B87",
            authTags: ["tlmyG/Hlqz8=", " ElaUX91grE8=\n"]
        ))
    }

    @Test("malformed or wrong-length tags never match")
    func malformedTagsDoNotMatch() {
        let identifier = "971DC496-F4A5-48D1-A648-7AFA0FD06B87"
        #expect(!IOSPairingAuthTag.matches(hostID: hostID, identifier: identifier, authTags: ["not base64 !!"]))
        #expect(!IOSPairingAuthTag.matches(hostID: hostID, identifier: identifier, authTags: [""]))
        #expect(!IOSPairingAuthTag.matches(hostID: hostID, identifier: identifier, authTags: ["ElaU"]))
        let longer = (IOSPairingAuthTag.derive(hostID: hostID, identifier: identifier) + Data([0])).base64EncodedString()
        #expect(!IOSPairingAuthTag.matches(hostID: hostID, identifier: identifier, authTags: [longer]))
        #expect(!IOSPairingAuthTag.matches(hostID: hostID, identifier: identifier, authTags: []))
    }

    @Test("derive yields 8 bytes")
    func deriveLength() {
        #expect(IOSPairingAuthTag.derive(hostID: hostID, identifier: "x").count == 8)
    }
}
