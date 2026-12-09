import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("iPhone Wi-Fi loss explanation and Local Network check (iphone-direct-wifi T5)", .timeLimit(.minutes(1)))
struct IOSNetworkLossExplanationTests {
    @Test("Each loss reason maps to its sentence and carries the reason as a field, under device_disconnected")
    func reasons() throws {
        let expected: [(String, String)] = [
            ("refused", "refused this Mac's heartbeat; reconnect it by cable once"),
            ("timeout", "stopped answering on Wi-Fi"),
            ("sleepy", "is asleep"),
            ("unresolved", "address did not resolve"),
            ("connection", "dropped"),
            ("endpoint", "address could not be used"),
            ("open", "could not open a Wi-Fi connection"),
            ("unreachable", "is not reachable on this network"),
        ]
        for (reason, fragment) in expected {
            let diagnostic = try #require(IOSNetworkLossExplanation.diagnostic(reason: reason, localNetworkAccess: .available))
            #expect(diagnostic.code == "device_disconnected")
            #expect(diagnostic.message.contains(fragment), "\(reason)")
            #expect(diagnostic.fields == [DiagnosticField(key: "networkLoss", value: reason)])
        }
        #expect(IOSNetworkLossExplanation.sentence(for: "something-new") == "The iPhone is not reachable on Wi-Fi.")
    }

    @Test("Nothing to say without a loss and with the permission fine or unknown")
    func nothing() {
        #expect(IOSNetworkLossExplanation.diagnostic(reason: nil, localNetworkAccess: .available) == nil)
        #expect(IOSNetworkLossExplanation.diagnostic(reason: nil, localNetworkAccess: .unknown) == nil)
        #expect(IOSNetworkLossExplanation.diagnostic(reason: nil, localNetworkAccess: nil) == nil)
    }

    @Test("A denied Local Network wins over the loss reason and names the Settings path, never sudo")
    func denied() throws {
        let diagnostic = try #require(IOSNetworkLossExplanation.diagnostic(reason: "timeout", localNetworkAccess: .denied))
        // Its own typed code, so a client never reads the message to tell it from a plain disconnection.
        #expect(diagnostic.code == "local_network_denied")
        #expect(diagnostic.message.contains("System Settings › Privacy & Security › Local Network"))
        #expect(!diagnostic.message.contains("sudo"))
        #expect(diagnostic.fields.map(\.key) == ["localNetworkAccess", "networkLoss"])
    }

    @Test("The Doctor's local_network check: left out without the direct path, passed, unknown, attention when denied")
    func doctorCheck() throws {
        #expect(try IOSNetworkLossExplanation.localNetworkCheck(nil) == nil)
        #expect(try IOSNetworkLossExplanation.localNetworkCheck(.available)?.status == .passed)
        #expect(try IOSNetworkLossExplanation.localNetworkCheck(.unknown)?.status == .unknown)
        let deniedCheck = try IOSNetworkLossExplanation.localNetworkCheck(.denied)
        let denied = try #require(deniedCheck)
        #expect(denied.code == "local_network")
        #expect(denied.status == .attention)
        #expect(denied.diagnostic?.code == "local_network_denied")
        #expect(denied.diagnostic?.message.contains("Local Network") == true)
    }

    @Test("Host checks include local_network only when the direct path reports a state")
    func hostChecks() async throws {
        let lockdown = StubLockdownForNetwork()
        let withAccess = IOSDeviceReadinessChecks(usbmuxdProbe: { 0 }, lockdown: lockdown, localNetworkAccess: { .denied })
        let checks = try await withAccess.hostChecks()
        #expect(checks.map(\.code) == ["usbmuxd", "local_network"])
        #expect(checks.last?.status == .attention)

        let without = IOSDeviceReadinessChecks(usbmuxdProbe: { 0 }, lockdown: lockdown)
        #expect(try await without.hostChecks().map(\.code) == ["usbmuxd"])
    }
}

private struct StubLockdownForNetwork: IOSLockdownReading {
    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        throw IOSLockdownFailure.other("unused")
    }
}
