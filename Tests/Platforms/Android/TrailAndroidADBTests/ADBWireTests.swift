import Foundation
import Testing

@testable import TrailAndroidADB

@Suite("adb server wire")
struct ADBWireTests {
    @Test("A request is its length as four lowercase hex digits, then the service")
    func encodesRequest() throws {
        #expect(try ADBWire.encodeRequest("host:version") == Data("000chost:version".utf8))
        #expect(throws: ADBServerError.self) { try ADBWire.encodeRequest("") }
        #expect(throws: ADBServerError.self) {
            try ADBWire.encodeRequest(String(repeating: "x", count: 0x10000))
        }
    }

    @Test("Length prefixes accept either hex case and reject anything else")
    func decodesLength() {
        #expect(ADBWire.decodeLength(Array("00ff".utf8)) == 255)
        #expect(ADBWire.decodeLength(Array("00FF".utf8)) == 255)
        #expect(ADBWire.decodeLength(Array("0x1f".utf8)) == nil)
        #expect(ADBWire.decodeLength(Array("123".utf8)) == nil)
    }

    @Test("Payloads split across reads come out whole, and an empty payload is one update")
    func decodesFramesIncrementally() throws {
        var decoder = ADBLengthPrefixedDecoder()
        let first = Data("0005hello0000000".utf8)
        #expect(try decoder.feed(first) == [Data("hello".utf8), Data()])
        #expect(decoder.bufferedByteCount == 3)
        #expect(try decoder.feed(Data("3abc".utf8)) == [Data("abc".utf8)])
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test("A corrupt length prefix is a protocol violation")
    func rejectsCorruptFrames() {
        var decoder = ADBLengthPrefixedDecoder()
        #expect(throws: ADBServerError.protocolViolation(detail: "invalid length prefix")) {
            try decoder.feed(Data("zzzzhello".utf8))
        }
    }
}

@Suite("adb device list")
struct ADBDeviceListTests {
    // Lines as the adb server printed them for a moto g54.
    @Test("Parses USB, Wi‑Fi, emulator and unauthorized rows")
    func parsesRealRows() {
        let entries = ADBDeviceListParser.parse("""
        TESTSERIAL01             device usb:1245184X product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:55
        192.0.2.116:43007   device product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:56
        emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:43
        TESTSERIAL01             unauthorized usb:1245184X transport_id:44
        """)
        #expect(entries.count == 4)
        #expect(entries[0].serial == "TESTSERIAL01")
        #expect(entries[0].state == .device)
        #expect(entries[0].transportKind == .usb)
        #expect(entries[0].model == "moto g54 5G")
        #expect(entries[0].transportID == "55")
        #expect(entries[1].transportKind == .networkAddress)
        #expect(entries[2].transportKind == .emulator)
        #expect(entries[3].state == .unauthorized)
        #expect(entries[3].transportKind == .usb)
    }

    @Test("A multi-word state stays whole and the list header is skipped")
    func parsesMultiWordState() {
        let entries = ADBDeviceListParser.parse("""
        List of devices attached
        R58N1234 no permissions (missing udev rules? user is in the plugdev group); see [http://developer.android.com/tools/device.html] usb:1-1 transport_id:3
        adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp offline transport_id:9
        """)
        #expect(entries.count == 2)
        guard case let .noPermissions(detail) = entries[0].state else {
            Issue.record("expected noPermissions, got \(entries[0].state)")
            return
        }
        #expect(detail.hasPrefix("no permissions (missing udev rules?"))
        #expect(entries[0].transportKind == .usb)
        #expect(entries[1].transportKind == .networkMDNS)
        #expect(entries[1].state == .offline)
    }

    // The row adb printed for the moto g54 after its mDNS instance was renamed on a name conflict:
    // read as serial `adb-TESTSERIAL01-aBcDeF` with the rest as state, the Wi-Fi route was never recognised.
    @Test("An mDNS instance renamed with a space keeps its whole name as the serial")
    func parsesRenamedMDNSInstance() {
        let entries = ADBDeviceListParser.parse("""
        TESTSERIAL01             device usb:17825792X product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:1127
        adb-TESTSERIAL01-aBcDeF (3)._adb-tls-connect._tcp device product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:1131
        """)
        #expect(entries.count == 2)
        #expect(entries[1].serial == "adb-TESTSERIAL01-aBcDeF (3)._adb-tls-connect._tcp")
        #expect(entries[1].state == .device)
        #expect(entries[1].transportKind == .networkMDNS)
        #expect(entries[1].transportID == "1131")
        #expect(ADBMDNSInstanceName.serialNumber(of: entries[1].serial) == "TESTSERIAL01")
        #expect(entries[0].serial == "TESTSERIAL01")
    }

    @Test("Unknown states are kept verbatim")
    func keepsUnknownState() {
        #expect(ADBDeviceListParser.parse("abc fastbootd transport_id:1").first?.state == .other("fastbootd"))
    }
}
