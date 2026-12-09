import Foundation
import Testing

@testable import TrailAndroidADB

@Suite("adb pairing parsers and values")
struct ADBPairingTests {
    @Test("A pair answer names the device through its guid")
    func parsesPaired() {
        #expect(
            ADBPairOutcome.parse("Successfully paired to 192.0.2.117:41789 [guid=adb-TESTSERIAL01-aBcDeF]\n")
                == .paired(guid: "adb-TESTSERIAL01-aBcDeF", serialNumber: "TESTSERIAL01")
        )
        #expect(
            ADBPairOutcome.parse("Successfully paired to 10.0.0.2:40000")
                == .paired(guid: nil, serialNumber: nil)
        )
    }

    @Test("A serial with dashes keeps them: only the last dash splits the suffix")
    func serialWithDashes() {
        #expect(ADBMDNSInstanceName.serialNumber(of: "adb-R5CT-1234-aB3dE") == "R5CT-1234")
        #expect(
            ADBMDNSInstanceName.serialNumber(of: "adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp") == "TESTSERIAL01"
        )
        #expect(ADBMDNSInstanceName.serialNumber(of: "trail-1a2b3c4d") == nil)
        #expect(ADBMDNSInstanceName.serialNumber(of: "adb--x") == nil)
    }

    @Test("Failed answers and anything unexpected are rejections with a bounded reason")
    func parsesRejected() {
        #expect(
            ADBPairOutcome.parse("Failed: Wrong password or invalid/expired pairing code")
                == .rejected(reason: "Wrong password or invalid/expired pairing code")
        )
        #expect(ADBPairOutcome.parse("something odd") == .rejected(reason: "something odd"))
        guard case let .rejected(reason) = ADBPairOutcome.parse("Failed: " + String(repeating: "x", count: 500)) else {
            Issue.record("expected a rejection")
            return
        }
        #expect(reason.count == 200)
    }

    @Test("connect answers")
    func parsesConnect() {
        #expect(ADBConnectOutcome.parse("connected to 10.0.0.2:5555\n") == .connected(alreadyConnected: false))
        #expect(ADBConnectOutcome.parse("already connected to 10.0.0.2:5555") == .connected(alreadyConnected: true))
        let refused = ADBConnectOutcome.parse("failed to connect to '192.0.2.117:38899': No route to host")
        #expect(refused.isNoRouteToHost)
        let other = ADBConnectOutcome.parse("failed to connect to '10.0.0.2:1': Connection refused")
        #expect(other == .failed(reason: "failed to connect to '10.0.0.2:1': Connection refused"))
        #expect(!other.isNoRouteToHost)
        #expect(!ADBConnectOutcome.connected(alreadyConnected: false).isNoRouteToHost)
    }

    @Test("disconnect answers")
    func parsesDisconnect() {
        #expect(ADBDisconnectOutcome.parse("disconnected 10.0.0.2:5555") == .disconnected)
        #expect(
            ADBDisconnectOutcome.parse("error: no such device '10.0.0.2:5555'")
                == .notConnected(reason: "error: no such device '10.0.0.2:5555'")
        )
    }

    @Test("mDNS services: three-field rows only, with the type kept")
    func parsesServices() throws {
        let text = """
        List of discovered mdns services
        trail-1a2b3c4d\t_adb-tls-pairing._tcp.\t192.0.2.117:41789
        adb-TESTSERIAL01-aBcDeF\t_adb-tls-connect._tcp\t192.0.2.117:38899
        broken row
        name\t_adb-tls-connect._tcp\tnot-an-address

        """
        let services = ADBMDNSService.parse(text)
        #expect(services.count == 2)
        #expect(services[0].isPairing && !services[0].isConnect)
        #expect(services[0].address == ADBHostAddress("192.0.2.117:41789"))
        #expect(services[1].isConnect)
        #expect(ADBMDNSInstanceName.serialNumber(of: services[1].instance) == "TESTSERIAL01")
    }

    @Test("mDNS check")
    func parsesCheck() {
        #expect(ADBMDNSService.isRunning(checkAnswer: "mdns daemon version [Openscreen discovery 0.0.0]\n"))
        #expect(!ADBMDNSService.isRunning(checkAnswer: "ERROR: mdns discovery disabled"))
    }

    @Test("Addresses are IPv4:port or [IPv6]:port and nothing else")
    func validatesAddresses() {
        #expect(ADBHostAddress("192.168.0.7:41789")?.description == "192.168.0.7:41789")
        #expect(ADBHostAddress("[fe80::1]:5555")?.description == "[fe80::1]:5555")
        #expect(ADBHostAddress("[fe80::1]:5555")?.host == "fe80::1")
        for bad in [
            "", "192.168.0.7", "192.168.0.7:0", "192.168.0.7:70000", "300.1.1.1:5555", "192.168.0:5555",
            "phone.local:5555", "192.168.0.7:5555:1", "[fe80::1]5555", "[fe80::1:5555", "192.168.0.7:55 55",
            "192.168.0.7:5555;rm", "[not ipv6]:5555", "[::1%en0]:5555",
        ] {
            #expect(ADBHostAddress(bad) == nil, "\(bad)")
        }
    }

    @Test("A secret is letters and digits only, and never prints")
    func secretIsRedacted() throws {
        #expect(ADBPairingSecret("") == nil)
        #expect(ADBPairingSecret("12:34") == nil)
        #expect(ADBPairingSecret("a b") == nil)
        #expect(ADBPairingSecret(String(repeating: "1", count: 65)) == nil)
        let secret = try #require(ADBPairingSecret("347291a1b2c3"))
        #expect(String(describing: secret) == "<redacted>")
        #expect(String(reflecting: secret) == "<redacted>")
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("347291"))
        #expect("\(secret)" == "<redacted>")
        #expect(secret.withValue { $0 } == "347291a1b2c3")
    }

    @Test("Renaming an error's service replaces only that service")
    func namesErrors() {
        let service = "host:pair:347291:10.0.0.2:40000"
        #expect(
            ADBServerError.failed(service: service, reason: "no").naming(service: service, as: "host:pair")
                == .failed(service: "host:pair", reason: "no")
        )
        #expect(
            ADBServerError.closed(service: service).naming(service: service, as: "host:pair")
                == .closed(service: "host:pair")
        )
        #expect(
            ADBServerError.failed(service: "other", reason: "no").naming(service: service, as: "host:pair")
                == .failed(service: "other", reason: "no")
        )
        #expect(
            ADBServerError.serverUnavailable(port: 5037).naming(service: service, as: "host:pair")
                == .serverUnavailable(port: 5037)
        )
    }
}
