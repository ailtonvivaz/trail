import Testing
@testable import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon protocol negotiation")
struct DaemonProtocolNegotiationTests {
    @Test("The current protocol is 0.6")
    func currentProtocolIsZeroDotThree() {
        #expect(DaemonWireProtocol.current == ProtocolVersion(major: 0, minor: 6))
        #expect(DaemonWireProtocol.currentText == "0.6")
    }

    @Test("A peer on the current version is accepted")
    func currentPeerIsAccepted() throws {
        #expect(try DaemonWireProtocol.negotiate("0.6") == DaemonWireProtocol.current)
    }

    @Test(
        "A peer on any other version is refused with protocol_mismatch",
        arguments: ["1.105", "0.1", "0.2", "0.4", "0.0", "2.0"]
    )
    func otherVersionIsRefusedCleanly(requested: String) throws {
        let error = #expect(throws: TrailError.self) {
            try DaemonWireProtocol.negotiate(requested)
        }
        #expect(error?.code == .protocolMismatch)
        #expect(error?.details.contains { $0.key == "supported" && $0.value == "0.6" } == true)
    }

    @Test("A refused peer does not stop the next valid negotiation")
    func refusalLeavesNegotiationUsable() throws {
        _ = try? DaemonWireProtocol.negotiate("1.105")
        #expect(try DaemonWireProtocol.negotiate("0.6") == DaemonWireProtocol.current)
    }

    @Test("A missing or malformed header is an invalid argument")
    func malformedHeaderIsInvalidArgument() {
        for requested in [nil, "", "1", "a.b", "1.2.3"] as [String?] {
            let error = #expect(throws: TrailError.self) {
                try DaemonWireProtocol.negotiate(requested)
            }
            #expect(error?.code == .invalidArgument)
        }
    }
}
