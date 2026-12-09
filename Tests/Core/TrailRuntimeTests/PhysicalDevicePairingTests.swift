import Foundation
import Testing

@testable import TrailRuntime

@Suite("Physical device pairing values")
struct PhysicalDevicePairingTests {
    @Test("A pairing secret never prints, reflects or dumps its value")
    func secretIsRedacted() {
        let secret = PhysicalDevicePairingSecret("347291")
        #expect(String(describing: secret) == "<redacted>")
        #expect(String(reflecting: secret) == "<redacted>")
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("347291"))
        #expect(secret.withValue { $0 } == "347291")
    }

    @Test("A request prints without its code")
    func requestDoesNotShowTheCode() {
        let request = PhysicalDevicePairingRequest(
            platform: .android, method: .code, code: PhysicalDevicePairingSecret("347291"), address: "10.0.0.2:40000"
        )
        #expect(!String(describing: request).contains("347291"))
        #expect(!String(reflecting: request).contains("347291"))
    }

    @Test("A ticket prints without its QR payload, and an attempt has no field for one")
    func ticketHidesThePayload() throws {
        let pairing = PhysicalDevicePairing(
            id: "p1", platform: .android, method: .qr, state: .waitingForScan,
            startedAt: Date(timeIntervalSince1970: 0), expiresAt: Date(timeIntervalSince1970: 120)
        )
        let ticket = PhysicalDevicePairingTicket(pairing: pairing, qrPayload: "WIFI:T:ADB;S:trail-1;P:secret123456;;")
        #expect(!String(describing: ticket).contains("secret123456"))
        #expect(!String(reflecting: ticket).contains("secret123456"))
        let encoded = String(decoding: try JSONEncoder().encode(pairing), as: UTF8.self)
        #expect(!encoded.contains("qrPayload"))
        #expect(!encoded.contains("secret123456"))
        #expect(!encoded.lowercased().contains("code\""))
    }

    @Test("Only the ends of an attempt are terminal")
    func terminalStates() {
        let terminal = PhysicalDevicePairingState.allCases.filter(\.isTerminal)
        #expect(Set(terminal) == [.connected, .pairedNotConnected, .failed, .cancelled, .expired])
    }

    @Test("The failure codes are the stable wire strings")
    func diagnosticCodes() {
        #expect(PhysicalDevicePairingDiagnostic.localNetworkDenied.rawValue == "adb_local_network_denied")
        #expect(PhysicalDevicePairingDiagnostic.pairingExpired.rawValue == "pairing_expired")
        let diagnostic = PhysicalDevicePairingDiagnostic.pairingRejected.diagnostic(message: "m")
        #expect(diagnostic == SafeDiagnostic(code: "pairing_rejected", message: "m"))
    }
}
