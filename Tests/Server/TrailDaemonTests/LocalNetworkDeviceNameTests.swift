import Testing
@testable import TrailDaemon

@Suite("Local network device name")
struct LocalNetworkDeviceNameTests {
    @Test("a hostname becomes a display name")
    func displayName() {
        #expect(LocalNetworkDeviceName.displayName(fromHostname: "iPhone-de-Ada.local.", sentName: "iPhone") == "iPhone de Ada")
        #expect(LocalNetworkDeviceName.displayName(fromHostname: "iPad.local", sentName: "iPad") == nil)
        #expect(LocalNetworkDeviceName.displayName(fromHostname: ".", sentName: "iPhone") == nil)
    }

    @Test("reverse names for IPv4 and IPv6")
    func reverse() {
        #expect(LocalNetworkDeviceName.reverseTarget("192.0.2.104")?.name == "104.2.0.192.in-addr.arpa.")
        #expect(LocalNetworkDeviceName.reverseTarget("::ffff:10.0.0.2")?.name == "2.0.0.10.in-addr.arpa.")
        #expect(LocalNetworkDeviceName.reverseTarget("127.0.0.1") == nil)
        #expect(LocalNetworkDeviceName.reverseTarget("fe80::1%en0")?.name.hasSuffix(".ip6.arpa.") == true)
    }
}
