import Foundation
import JavaScriptCore
import NIOCore
import NIOPosix
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Network sharing domains and requests")
struct NetworkSharingParsingTests {
    @Test("A domain is the host name in what the person typed", arguments: [
        ("hml.example.com", "hml.example.com"),
        ("  https://HML.Example.com:8443/path?a=1 ", "hml.example.com"),
        ("*.example.com.", "*.example.com"),
        ("https://HML-*.Example.com/x", "hml-*.example.com"), ("*-api.example.com", "*-api.example.com"),
        ("*", nil), ("*.com", nil), ("example.*", nil), ("*.*.com", nil), ("a*b*.example.com", "a*b*.example.com"),
        ("ex**ample.com", nil), ("ex**.example.com", "ex**.example.com"), ("a?.example.com", nil), ("[a].example.com", nil),
        ("localhost", nil), ("192.0.2.10", nil), ("", nil), ("a..b", nil), ("-a.example.com", nil),
        ("exa mple.com", nil), ("example.com\"];alert(1)", nil),
    ] as [(String, String?)])
    func normalizes(text: String, domain: String?) {
        #expect(NetworkSharingDomains.normalized(text) == domain)
    }

    /// (entry, host, covered). One table for the relay check and for the proxy file's JavaScript.
    static let coverage: [(String, String, Bool)] = [
        ("example.com", "example.com", true), ("example.com", "EXAMPLE.com.", true),
        ("example.com", "api.example.com", false), ("example.com", "badexample.com", false),
        ("*.example.com", "api.example.com", true), ("*.example.com", "a.b.example.com", true),
        ("*.example.com", "example.com", false), ("*.example.com", ".example.com", false),
        ("*.example.com", "api.example.com.evil.test", false), ("*.example.com", "badexample.com", false),
        ("hml-*.example.com", "hml-api.example.com", true), ("hml-*.example.com", "hml-.example.com", false),
        ("hml-*.example.com", "hml-a.b.example.com", true), ("hml-*.example.com", "hom-api.example.com", false),
        ("hml-*.example.com", "xhml-api.example.com", false), ("hml-*.example.com", "hml-api.example.com.evil.test", false),
        ("*-api.example.com", "x-api.example.com", true), ("*-api.example.com", "x-api.example.com.evil.test", false),
        ("*-api.example.com", "evil.test/x-api.example.com", false), ("*-api.example.com", "-api.example.com", false),
        ("*-api.example.com", "x-api.example.com?a.example.com", false), ("*-api.example.com", "x_api.example.com", false),
        ("a*b*c.example.com", "abc.example.com", true), ("a*b*c.example.com", "axxbxxc.example.com", true),
        ("a*b*c.example.com", "acb.example.com", false), ("a*b*c.example.com", "ab.example.com", false),
        ("a*a.example.com", "a.example.com", false), ("a*a.example.com", "aa.example.com", true),
        ("hml-api.example.com", "hml-api.example.com", true), ("hml-api.example.com", "x.hml-api.example.com", false),
        ("*.example.com", "a..example.com", false), ("ex**.example.com", "exa.example.com", true), ("*.example.com", "a b.example.com", false),
    ]

    @Test("An entry covers the hosts its pattern says and nothing that only ends alike", arguments: coverage)
    func covers(entry: String, host: String, covered: Bool) {
        #expect(NetworkSharingDomains.cover(host, domains: [entry]) == covered)
    }

    /// A device hands the proxy file host names its system already parsed; the rows that are not host names are
    /// the relay check's alone.
    @Test("The proxy file sends the same hosts through this Mac as the relay check allows", arguments: coverage.filter { NetworkSharingDomains.isHostName($0.1) })
    func proxyFileAgrees(entry: String, host: String, covered: Bool) throws {
        let context = try #require(JSContext())
        // `shExpMatch` is the device's; this one follows the PAC definition (`*` any run, `?` one character).
        context.evaluateScript("""
        function shExpMatch(text, glob) {
          var pattern = glob.replace(/[.+^${}()|[\\]\\\\]/g, "\\\\$&").replace(/\\*/g, ".*").replace(/\\?/g, ".");
          return new RegExp("^" + pattern + "$").test(text);
        }
        """)
        let file = String(decoding: NetworkSharingResponse.proxyFile(domains: [entry], macHost: "192.0.2.1", port: 7412), as: UTF8.self)
        let script = String(try #require(file.components(separatedBy: "\r\n\r\n").last))
        context.evaluateScript(script)
        let answer = context.evaluateScript("FindProxyForURL('https://x/', \(Self.quoted(host)))")?.toString()
        #expect(answer == (covered ? "PROXY 192.0.2.1:7412" : "DIRECT"))
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    @Test("CONNECT asks for a tunnel, an absolute URL is forwarded, a path is for this Mac")
    func targets() throws {
        #expect(try request("CONNECT api.example.com:8443 HTTP/1.1\r\nHost: x").target
            == .tunnel(host: "api.example.com", port: 8443))
        #expect(try request("GET /add/abc?x=1 HTTP/1.1\r\nHost: x").target == .local(path: "/add/abc"))
        let forward = try request(
            "GET http://api.example.com/a?b=1 HTTP/1.1\r\nHost: api.example.com\r\nProxy-Connection: keep-alive"
        )
        #expect(forward.target == .forward(
            host: "api.example.com", port: 80,
            head: Array("GET /a?b=1 HTTP/1.1\r\nHost: api.example.com\r\nConnection: close\r\n\r\n".utf8)
        ))
    }

    @Test("A forwarded request names the server of its URL, whatever its Host field says")
    func forwardsTheURLsHost() throws {
        let forward = try request("GET http://api.example.com:8080/ HTTP/1.1\r\nHost: other.test\r\nAccept: */*\r\nhost: b.test")
        #expect(forward.target == .forward(
            host: "api.example.com", port: 8080,
            head: Array("GET / HTTP/1.1\r\nHost: api.example.com:8080\r\nAccept: */*\r\nConnection: close\r\n\r\n".utf8)
        ))
    }

    @Test("A head that is not a usable HTTP/1 request is refused", arguments: [
        "", "GET", "GET / HTTP/2", "CONNECT [::1]:443 HTTP/1.1", "CONNECT host:99999 HTTP/1.1",
        "GET http://user@example.com/ HTTP/1.1", "GET ftp://example.com/ HTTP/1.1",
        // The system would cut these names and connect to 10.0.0.5.
        "CONNECT 10.0.0.5\0.example.com:443 HTTP/1.1", "GET http://10.0.0.5\0.example.com/ HTTP/1.1",
        "CONNECT 10.0.0.5#.example.com:443 HTTP/1.1", "CONNECT 10.0.0.5%a.example.com:443 HTTP/1.1",
        "CONNECT a..example.com:443 HTTP/1.1", "CONNECT .:443 HTTP/1.1",
        "GET http://example.com/ HTTP/1.1\r\nX: a\nHost: other.test", "GET http://example.com/ HTTP/1.1\r\nX: a\0",
    ])
    func refusesBadHeads(head: String) {
        #expect(NetworkSharingRequest(head: Array(head.utf8)) == nil)
    }

    private func request(_ head: String) throws -> NetworkSharingRequest {
        try #require(NetworkSharingRequest(head: Array(head.utf8)))
    }
}

@Suite("Network sharing service")
struct NetworkSharingServiceTests {
    private static let mac = "192.0.2.1"
    private static let phone = "192.0.2.20"
    private static let other = "192.0.2.30"

    @Test("Turning on needs a domain, and removing the last one turns it off")
    func needsDomain() async throws {
        let fixture = try Fixture()
        let refused = await #expect(throws: TrailError.self) { try await fixture.service.setEnabled(true) }
        #expect(refused?.details.contains(.init(key: "reason", value: "no_domains")) == true)

        _ = try await fixture.service.addDomain("https://example.com/")
        let on = try await fixture.service.setEnabled(true)
        #expect(on.enabled && on.listening && on.issue == nil)

        let off = try await fixture.service.removeDomain("example.com")
        #expect(!off.enabled && off.domains.isEmpty)
        #expect(await fixture.listener.boundAddresses.isEmpty)
    }

    @Test("An invitation adds one device; the same device may open it again, another may not")
    func invitationWorksOnce() async throws {
        let fixture = try await Fixture.sharing()
        let path = try await fixture.invitationPath()

        let setup = try await fixture.location(path, from: Self.phone)
        #expect(setup.hasPrefix("/setup/"))
        #expect(try await fixture.location(path, from: Self.phone) == setup)
        #expect(try await fixture.text(path, from: Self.other).contains("Scan the code"))
        #expect(try await fixture.service.snapshot().devices.count == 1)
    }

    @Test("A device that reads another code keeps its entry and address, set up or not", arguments: [false, true])
    func rescanKeepsTheDevice(isSetUp: Bool) async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        if isSetUp { _ = try await fixture.text("/\(code)", from: Self.phone) }
        #expect(try await fixture.addDevice(from: Self.phone) == code)
        // Its browser says which device it is after its IP changed.
        #expect(try await fixture.addDevice(from: Self.other, cookie: code) == code)
        #expect(try await fixture.service.snapshot().devices.count == 1)
        #expect(await (fixture.connect("example.com", from: Self.phone) != nil) == isSetUp)
        #expect(await fixture.connect("example.com", from: Self.other) == nil)
    }

    @Test("Another device, an IP not seen for long and a removed device each get an entry of their own")
    func rescanAddsOthers() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        _ = try await fixture.text("/\(code)", from: Self.phone)
        #expect(try await fixture.addDevice(from: Self.other) != code)
        #expect(try await fixture.addDevice(from: Self.phone, userAgent: "Mozilla/5.0 (Linux; Android 15)") != code)
        fixture.clock.advance(NetworkSharingService.recognitionLifetime + 1)
        #expect(try await fixture.addDevice(from: Self.phone) != code)

        let id = try #require(try await fixture.service.snapshot().devices.first { $0.device.code == code }?.device.id)
        _ = try await fixture.service.removeDevice(id: id)
        #expect(try await fixture.addDevice(from: Self.phone, cookie: code) != code)
    }

    @Test("The page learns through the proxy that the Wi-Fi settings have the device's address")
    func checksThroughTheProxy() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        let check = "http://\(NetworkSharingRequest.checkHost)/\(code)"
        #expect(try await fixture.text(check, from: Self.phone).contains("403"))
        #expect(try await fixture.text("/\(code)", from: Self.phone).contains(NetworkSharingRequest.checkHost))
        #expect(try await fixture.text(check, from: Self.phone).contains("200 OK"))
        #expect(try await fixture.text(check, from: Self.other).contains("403"))

        // Reading a code again asks anew: the person may have turned the Wi-Fi proxy off.
        _ = try await fixture.addDevice(from: Self.phone)
        #expect(try await fixture.text("/setup/\(code)/status", from: Self.phone).contains(#"{"ready":false}"#))
    }

    @Test("An Android device is called by its model, which its system says, not by its random network name")
    func namesAndroid() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone, userAgent: "Mozilla/5.0 (Linux; Android 10; K)")
        #expect(try await fixture.service.snapshot().devices.map(\.device.name) == [nil])
        let system = "Dalvik/2.1.0 (Linux; U; Android 15; Pixel 9 Build/AP4A.250105.002)"
        _ = try await fixture.text("/\(code)", from: Self.phone, userAgent: system)
        #expect(try await fixture.service.snapshot().devices.map(\.device.name) == ["Pixel 9"])
    }

    @Test("A replaced invitation works until it expires; closing the sheet ends them all")
    func invitationLifetime() async throws {
        let fixture = try await Fixture.sharing()
        let first = try await fixture.invitationPath()
        fixture.clock.advance(60)
        let second = try await fixture.invitationPath()
        #expect(try await fixture.location(first, from: Self.phone).hasPrefix("/setup/"))

        fixture.clock.advance(91)
        #expect(try await fixture.text(second, from: Self.other).contains("Scan the code"))

        let third = try await fixture.invitationPath()
        await fixture.service.endInvitations()
        #expect(try await fixture.text(third, from: Self.other).contains("Scan the code"))
    }

    @Test("The proxy relays only for the IP that fetched its file, and only to the domains")
    func relaysForKnownDevices() async throws {
        let fixture = try await Fixture.sharing()
        _ = try await fixture.service.addDomain("*.example.com")
        let code = try await fixture.addDevice(from: Self.phone)
        #expect(await fixture.connect("api.example.com", from: Self.phone) == nil)

        let file = try await fixture.text("/\(code)", from: Self.phone)
        #expect(file.contains(#"var domains = ["example.com", "*.example.com"];"#))
        #expect(file.contains(#"return "PROXY \#(Self.mac):\#(NetworkSharingService.defaultPort)";"#))
        #expect(!file.contains("; DIRECT"))

        let id = try #require(try await fixture.service.snapshot().devices.first?.device.id)
        #expect(await fixture.connect("api.example.com", from: Self.phone) == id)
        #expect(await fixture.connect("other.test", from: Self.phone) == nil)
        #expect(await fixture.connect("api.example.com", from: Self.other) == nil)
    }

    @Test("A device whose IP changed is known again at its next file, and the old IP is not")
    func followsTheDevice() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        _ = try await fixture.text("/\(code)", from: Self.phone)
        _ = try await fixture.text("/\(code)", from: Self.other)
        #expect(await fixture.connect("example.com", from: Self.phone) == nil)
        #expect(await fixture.connect("example.com", from: Self.other) != nil)
    }

    @Test("A browser that opens the device's address gets the steps, and is not taken for the Wi-Fi settings")
    func browserGetsTheSteps() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        #expect(try await fixture.location("/\(code)", from: Self.phone, browser: true) == "/setup/\(code)")
        #expect(try await fixture.text("/setup/\(code)/status", from: Self.phone).contains(#"{"ready":false}"#))
        _ = try await fixture.text("/\(code)", from: Self.phone)
        #expect(try await fixture.text("/setup/\(code)/status", from: Self.phone).contains(#"{"ready":true}"#))
    }

    @Test("The setup page is in the device's language and has its steps", arguments: [
        ("pt-BR,pt;q=0.9", "Use a rede do"), ("zh-Hans-CN,zh;q=0.9", "使用Mac的网络"), ("fr-FR,en;q=0.8", "Use the Mac"),
        ("", "Use the Mac"),
    ])
    func pageLanguage(language: String, title: String) async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone, userAgent: "Mozilla/5.0 (Linux; Android 15)")
        let page = try await fixture.text("/setup/\(code)", from: Self.phone, language: language)
        #expect(page.contains(title))
        #expect(page.contains("http://\(Self.mac):\(NetworkSharingService.defaultPort)/\(code)"))
        #expect(!page.contains("ⓘ"))
    }

    @Test("Only Android is offered this Mac's name in its address", arguments: [
        ("Mozilla/5.0 (Linux; Android 15)", true), ("Mozilla/5.0 (iPhone)", false), ("Mozilla/5.0 (Macintosh)", false),
    ])
    func offersTheName(userAgent: String, isOffered: Bool) async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone, userAgent: userAgent)
        let page = try await fixture.text("/setup/\(code)", from: Self.phone, browser: true, userAgent: userAgent)
        #expect(page.contains("ada-mac.local") == isOffered)
    }

    @Test("Removing a device refuses it and closes its connections only")
    func removesOneDevice() async throws {
        let fixture = try await Fixture.sharing()
        let first = try await fixture.addDevice(from: Self.phone)
        let second = try await fixture.addDevice(from: Self.other)
        _ = try await fixture.text("/\(first)", from: Self.phone)
        _ = try await fixture.text("/\(second)", from: Self.other)
        let id = try #require(await fixture.connect("example.com", from: Self.phone))
        let kept = try #require(await fixture.connect("example.com", from: Self.other))

        let left = try await fixture.service.removeDevice(id: id)
        #expect(left.devices.map(\.device.id) == [kept])
        #expect(await fixture.connect("example.com", from: Self.phone) == nil)
        #expect(await fixture.connect("example.com", from: Self.other) == kept)
        #expect(await fixture.listener.closes(id, "example.com"))
        #expect(await !fixture.listener.closes(kept, "example.com"))
    }

    @Test("Sharing left on comes back at boot, with its domains, devices and port")
    func restores() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        _ = try await fixture.text("/\(code)", from: Self.phone)

        let again = fixture.rebooted()
        await again.service.restore()
        let snapshot = try await again.service.snapshot()
        #expect(snapshot.enabled && snapshot.listening)
        #expect(await again.connect("example.com", from: Self.phone) != nil)
    }

    @Test("A port in use moves to the next one when the person turns it on, never at boot")
    func portInUse() async throws {
        let fixture = try Fixture()
        _ = try await fixture.service.addDomain("example.com")
        await fixture.listener.take(NetworkSharingService.defaultPort)
        let on = try await fixture.service.setEnabled(true)
        #expect(on.port == NetworkSharingService.defaultPort + 1)

        let again = fixture.rebooted()
        await again.listener.take(on.port)
        await again.service.restore()
        let snapshot = try await again.service.snapshot()
        #expect(snapshot.enabled && snapshot.port == on.port && snapshot.issue == .portUnavailable)
    }

    @Test("Turning on without being able to save it leaves no port open")
    func failedSave() async throws {
        let fixture = try Fixture()
        _ = try await fixture.service.addDomain("example.com")
        // A file where the folder was: nothing can be saved there.
        try FileManager.default.removeItem(at: fixture.directory)
        try Data().write(to: fixture.directory)
        await #expect(throws: (any Error).self) { try await fixture.service.setEnabled(true) }
        #expect(await fixture.listener.boundAddresses.isEmpty)
        #expect(try await !fixture.service.snapshot().enabled)
    }

    @Test("A saved port that does not exist becomes the default one")
    func invalidPort() async throws {
        let fixture = try Fixture()
        try NetworkSharingStore(directory: fixture.directory).save(.init(enabled: true, port: 70000, domains: ["example.com"]))
        await fixture.service.restore()
        let snapshot = try await fixture.service.snapshot()
        #expect(snapshot.listening && snapshot.port == NetworkSharingService.defaultPort)
    }

    @Test("A device set up with an address this Mac no longer has says so")
    func addressChanged() async throws {
        let fixture = try await Fixture.sharing()
        _ = try await fixture.addDevice(from: Self.phone)
        #expect(try await fixture.service.snapshot().devices.first?.addressChanged == false)
        await fixture.listener.move(to: ["192.0.2.2"])
        #expect(try await fixture.service.snapshot().devices.first?.addressChanged == true)
        await fixture.listener.move(to: [])
        #expect(try await fixture.service.snapshot().issue == .noLocalNetwork)
    }

    @Test("A device set up with this Mac's name keeps working when the address changes")
    func followsTheName() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        let file = try await fixture.text("/\(code)", from: Self.phone, mac: "Ada-Mac.local")
        #expect(file.contains(#"return "PROXY ada-mac.local:\#(NetworkSharingService.defaultPort)";"#))
        await fixture.listener.move(to: ["192.0.2.2"])
        #expect(try await fixture.service.snapshot().devices.first?.addressChanged == false)
        // Only this Mac's own name goes into the file, never whatever the request says.
        #expect(try await fixture.text("/\(code)", from: Self.phone, mac: "evil.test").contains("PROXY \(Self.mac):"))
    }

    @Test("A device is in use only while it has a relay open, not on a proxy file fetch, and each change is announced", .timeLimit(.minutes(1)))
    func announcesUse() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        _ = try await fixture.text("/\(code)", from: Self.phone)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == false)
        let id = try #require(await fixture.connect("example.com", from: Self.phone))

        var changes = fixture.service.changes().makeAsyncIterator()
        #expect(await fixture.service.relayOpened(deviceID: id, host: "example.com"))
        await changes.next()
        #expect(try await fixture.service.snapshot().devices.first?.inUse == true)
        await fixture.service.relayClosed(deviceID: id)
        await changes.next()
        #expect(try await fixture.service.snapshot().devices.first?.inUse == false)
        #expect(await !fixture.service.relayOpened(deviceID: id, host: "other.test"))
    }

    @Test("A proxy file fetch marks the device ready without marking it in use, while a relay holds in use through grace")
    func staysInUse() async throws {
        let fixture = try Fixture(useGrace: .seconds(600))
        _ = try await fixture.service.addDomain("example.com")
        _ = try await fixture.service.setEnabled(true)
        let code = try await fixture.addDevice(from: Self.phone)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == false)
        _ = try await fixture.text("/\(code)", from: Self.phone)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == false)
        #expect(try await fixture.service.snapshot().devices.first?.device.lastUsedAt != nil)
        #expect(try await fixture.text("/setup/\(code)/status", from: Self.phone).contains(#"{"ready":true}"#))
        let id = try #require(await fixture.connect("example.com", from: Self.phone))
        #expect(await fixture.service.relayOpened(deviceID: id, host: "example.com"))
        #expect(try await fixture.service.snapshot().devices.first?.inUse == true)
        await fixture.service.relayClosed(deviceID: id)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == true)
        #expect(try await fixture.service.setEnabled(false).devices.first?.inUse == false)
    }
}

@Suite("Network sharing DNS and errno")
struct NetworkDirectDNSTests {
    @Test("Encodes a standard recursive A query and rejects invalid host names")
    func encodesAQuery() throws {
        let packet = try #require(NetworkDirectDNS.encodeAQuery(host: "API.Example.com.", transactionID: 0x1A2B))
        let expected: [UInt8] = [
            0x1A, 0x2B, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            3, 0x61, 0x70, 0x69, 7, 0x65, 0x78, 0x61, 0x6D, 0x70, 0x6C, 0x65, 3, 0x63, 0x6F, 0x6D, 0x00,
            0x00, 0x01, 0x00, 0x01,
        ]
        #expect(packet == expected)
        #expect(NetworkDirectDNS.encodeAQuery(host: "", transactionID: 1) == nil)
        #expect(NetworkDirectDNS.encodeAQuery(host: "a..b", transactionID: 1) == nil)
        #expect(NetworkDirectDNS.encodeAQuery(host: String(repeating: "a", count: 64) + ".com", transactionID: 1) == nil)
    }

    @Test("Decodes direct A records and CNAME chains with compression pointers")
    func decodesDirectAndCNAMEChain() throws {
        let direct = Self.makeResponse(
            transactionID: 0x4242,
            questionHost: "api.example.com",
            answers: [
                .a(ownerOffset: 12, ip: (100, 64, 0, 10)),
                .a(ownerOffset: 12, ip: (100, 64, 0, 11)),
            ]
        )
        #expect(
            try NetworkDirectDNS.decodeAResponse(direct, expectedTransactionID: 0x4242, queriedHost: "api.example.com")
                == ["100.64.0.10", "100.64.0.11"]
        )

        // api.example.com -> CNAME edge.example.net -> A 100.64.0.58 (using compression pointers)
        let chained = Self.makeCNAMEChainResponse(
            transactionID: 0x5555,
            questionHost: "api.example.com",
            cnameTarget: "edge.example.net",
            ip: (100, 64, 0, 58)
        )
        #expect(
            try NetworkDirectDNS.decodeAResponse(chained, expectedTransactionID: 0x5555, queriedHost: "api.example.com")
                == ["100.64.0.58"]
        )
    }

    @Test("Rejects mismatched transaction IDs, non-responses, error RCODEs and truncated packets")
    func rejectsInvalidHeaderResponses() {
        let valid = Self.makeResponse(
            transactionID: 0x1111, questionHost: "api.example.com", answers: [.a(ownerOffset: 12, ip: (100, 64, 0, 1))]
        )
        #expect(throws: NetworkDirectDNS.DecodeError.mismatchedTransactionID) {
            try NetworkDirectDNS.decodeAResponse(valid, expectedTransactionID: 0x2222)
        }

        var notResponse = valid
        notResponse[2] = 0x01 // QR = 0
        #expect(throws: NetworkDirectDNS.DecodeError.notAResponse) {
            try NetworkDirectDNS.decodeAResponse(notResponse, expectedTransactionID: 0x1111)
        }

        var nxdomain = valid
        nxdomain[3] = 0x83 // RCODE = 3 (NXDOMAIN)
        #expect(throws: NetworkDirectDNS.DecodeError.errorResponse(rcode: 3)) {
            try NetworkDirectDNS.decodeAResponse(nxdomain, expectedTransactionID: 0x1111)
        }

        var truncatedFlag = valid
        truncatedFlag[2] = 0x83 // QR=1, TC=1, RD=1
        #expect(throws: NetworkDirectDNS.DecodeError.truncatedMessage) {
            try NetworkDirectDNS.decodeAResponse(truncatedFlag, expectedTransactionID: 0x1111)
        }

        #expect(throws: NetworkDirectDNS.DecodeError.truncated) {
            try NetworkDirectDNS.decodeAResponse([0x11, 0x11, 0x81], expectedTransactionID: 0x1111)
        }
    }

    @Test("Rejects out-of-bounds and looping compression pointers")
    func rejectsMalformedPointers() {
        // Out-of-bounds pointer in question section (offset 12 -> 0x3FF)
        let oob: [UInt8] = [
            0x00, 0x01, 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xC3, 0xFF, 0x00, 0x01, 0x00, 0x01,
        ]
        #expect(throws: NetworkDirectDNS.DecodeError.invalidPointer) {
            try NetworkDirectDNS.decodeAResponse(oob, expectedTransactionID: 1)
        }

        // Self-looping pointer at offset 12 -> offset 12
        let selfLoop: [UInt8] = [
            0x00, 0x01, 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01,
        ]
        #expect(throws: NetworkDirectDNS.DecodeError.pointerLoop) {
            try NetworkDirectDNS.decodeAResponse(selfLoop, expectedTransactionID: 1)
        }

        // Two-hop pointer cycle: offset 12 -> offset 14 -> offset 12
        let twoHopLoop: [UInt8] = [
            0x00, 0x01, 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xC0, 0x0E, 0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01,
        ]
        #expect(throws: NetworkDirectDNS.DecodeError.pointerLoop) {
            try NetworkDirectDNS.decodeAResponse(twoHopLoop, expectedTransactionID: 1)
        }
    }

    @Test("Parses IPv4 nameservers from resolv.conf in order, skipping comments, IPv6 and duplicates")
    func parsesResolvConf() {
        let text = """
        # Generated by system
        search example.com
        nameserver 192.0.2.53 # inline comment
        nameserver 2001:db8::53
        nameserver\t198.51.100.53 ; semicolon comment
        nameserver 192.0.2.53
        nameserver not-an-ip
        ; nameserver 203.0.113.1
        nameserver 203.0.113.53
        """
        #expect(NetworkDirectDNS.parseResolvConf(text) == [
            .init(host: "192.0.2.53"),
            .init(host: "198.51.100.53"),
            .init(host: "203.0.113.53"),
        ])
    }

    @Test("Classifies private, CGNAT, local and public IP addresses accurately", arguments: [
        ("10.0.0.1", NetworkDirectDNS.AddressClassification.private),
        ("172.15.255.255", .public),
        ("172.16.0.1", .private),
        ("172.31.255.254", .private),
        ("172.32.0.1", .public),
        ("192.168.1.1", .private),
        ("100.63.255.255", .public),
        ("100.64.0.1", .private),
        ("100.127.255.254", .private),
        ("100.128.0.1", .public),
        ("127.0.0.1", .local),
        ("169.254.1.1", .local),
        ("192.0.2.10", .public),
        ("198.51.100.20", .public),
        ("::ffff:100.64.0.5", .private),
        ("fc00::1", .private),
        ("2001:db8::1", .public),
    ] as [(String, NetworkDirectDNS.AddressClassification)])
    func classifiesAddresses(address: String, expected: NetworkDirectDNS.AddressClassification) {
        #expect(NetworkDirectDNS.classify(address: address) == expected)
    }

    @Test("Public-only detection requires every resolved address to be public")
    func detectsPublicOnly() {
        #expect(NetworkDirectDNS.isPublicOnly(["192.0.2.10", "198.51.100.20"]))
        #expect(!NetworkDirectDNS.isPublicOnly(["100.64.0.10", "192.0.2.10"]))
        #expect(!NetworkDirectDNS.isPublicOnly(["10.0.0.5"]))
        #expect(!NetworkDirectDNS.isPublicOnly(["127.0.0.1"]))
        #expect(!NetworkDirectDNS.isPublicOnly([]))
    }

    @Test("Identifies IP literals and local-only host names that should stay on the system resolver", arguments: [
        ("127.0.0.1", true), ("192.0.2.1", true), ("::1", true), ("[::1]", true),
        ("localhost", true), ("LOCALHOST.", true), ("api.localhost", true), ("ada-mac.local", true),
        ("api.example.com", false), ("local.example.com", false),
    ] as [(String, Bool)])
    func identifiesLocalOrLiteral(host: String, expected: Bool) {
        #expect(NetworkDirectDNS.isLocalOrLiteral(host) == expected)
    }

    @Test("Absorbs initial and identical network path snapshots and emits only real changes")
    func filtersRedundantNetworkPathSnapshots() {
        let base = RemoteListenAddresses.PathSignature(
            status: "satisfied",
            interfaces: ["en0:wifi"],
            gateways: ["192.0.2.1:0"],
            supportsDNS: true,
            supportsIPv4: true,
            supportsIPv6: false,
            localAddresses: [RemoteListenAddress(address: "192.0.2.10")],
            nameservers: ["192.0.2.53"]
        )
        #expect(!RemoteListenAddresses.shouldEmitChange(previous: nil, current: base))
        #expect(!RemoteListenAddresses.shouldEmitChange(previous: base, current: base))

        let vpnChanged = RemoteListenAddresses.PathSignature(
            status: "satisfied",
            interfaces: ["en0:wifi", "utun4:other"],
            gateways: ["192.0.2.1:0"],
            supportsDNS: true,
            supportsIPv4: true,
            supportsIPv6: false,
            localAddresses: [RemoteListenAddress(address: "192.0.2.10")],
            nameservers: ["192.0.2.53"]
        )
        #expect(RemoteListenAddresses.shouldEmitChange(previous: base, current: vpnChanged))

        let dnsChanged = RemoteListenAddresses.PathSignature(
            status: "satisfied",
            interfaces: ["en0:wifi"],
            gateways: ["192.0.2.1:0"],
            supportsDNS: true,
            supportsIPv4: true,
            supportsIPv6: false,
            localAddresses: [RemoteListenAddress(address: "192.0.2.10")],
            nameservers: ["198.51.100.53"]
        )
        #expect(RemoteListenAddresses.shouldEmitChange(previous: base, current: dnsChanged))
    }

    @Test("Extracts POSIX errno codes from NIO, POSIX and Foundation errors")
    func extractsPOSIXErrno() async throws {
        #expect(NetworkPOSIXErrno.code(from: IOError(errnoCode: ECONNRESET, reason: "reset")) == ECONNRESET)
        #expect(NetworkPOSIXErrno.code(from: POSIXError(.EADDRINUSE)) == EADDRINUSE)
        #expect(NetworkPOSIXErrno.code(from: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))) == ETIMEDOUT)
        #expect(NetworkPOSIXErrno.code(from: NetworkDirectDNS.QueryError.timedOut) == nil)

        // Obtain a real NIOConnectionError by dialing a closed loopback port (ECONNREFUSED).
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let closedPort = try #require(probe.localAddress?.port)
        try await probe.close()
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: closedPort).get()
            try await channel.close()
            Issue.record("Expected connecting to a closed port to fail")
        } catch {
            #expect(NetworkPOSIXErrno.code(from: error) == ECONNREFUSED)
        }
    }

    private enum AnswerSpec {
        case a(ownerOffset: UInt16, ip: (UInt8, UInt8, UInt8, UInt8))
    }

    private static func makeResponse(
        transactionID: UInt16,
        questionHost: String,
        answers: [AnswerSpec]
    ) -> [UInt8] {
        var packet = NetworkDirectDNS.encodeAQuery(host: questionHost, transactionID: transactionID)!
        packet[2] = 0x81 // QR=1, RD=1
        packet[3] = 0x80 // RA=1, RCODE=0
        packet[6] = UInt8(answers.count >> 8)
        packet[7] = UInt8(answers.count & 0xFF)
        for answer in answers {
            switch answer {
            case let .a(ownerOffset, ip):
                packet.append(0xC0 | UInt8((ownerOffset >> 8) & 0x3F))
                packet.append(UInt8(ownerOffset & 0xFF))
                packet.append(contentsOf: [0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04])
                packet.append(contentsOf: [ip.0, ip.1, ip.2, ip.3])
            }
        }
        return packet
    }

    static func makeCNAMEChainResponse(
        transactionID: UInt16,
        questionHost: String,
        cnameTarget: String,
        ip: (UInt8, UInt8, UInt8, UInt8)
    ) -> [UInt8] {
        var packet = NetworkDirectDNS.encodeAQuery(host: questionHost, transactionID: transactionID)!
        packet[2] = 0x81
        packet[3] = 0x80
        packet[6] = 0x00
        packet[7] = 0x02 // 2 answers: CNAME + A

        // Answer 1: pointer to question name (offset 12) -> CNAME cnameTarget
        var targetWire: [UInt8] = []
        for label in cnameTarget.split(separator: ".") {
            let bytes = Array(label.utf8)
            targetWire.append(UInt8(bytes.count))
            targetWire.append(contentsOf: bytes)
        }
        targetWire.append(0x00)

        packet.append(contentsOf: [0xC0, 0x0C])
        packet.append(contentsOf: [0x00, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C])
        packet.append(UInt8(targetWire.count >> 8))
        packet.append(UInt8(targetWire.count & 0xFF))
        let cnameOffset = UInt16(packet.count)
        packet.append(contentsOf: targetWire)

        // Answer 2: pointer to CNAME target -> A ip
        packet.append(0xC0 | UInt8((cnameOffset >> 8) & 0x3F))
        packet.append(UInt8(cnameOffset & 0xFF))
        packet.append(contentsOf: [0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04])
        packet.append(contentsOf: [ip.0, ip.1, ip.2, ip.3])
        return packet
    }
}

@Suite("Network sharing listener")
struct NetworkSharingListenerTests {
    @Test("Bytes pass through the tunnel as they are, and removing the device closes it")
    func tunnels() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EchoHandler()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let echoPort = try #require(echo.localAddress?.port)
        let sharing = try await LoopbackSharing()

        let client = try await sharing.client()
        try await client.send("CONNECT 127.0.0.1:\(echoPort) HTTP/1.1\r\n\r\nearly")
        #expect(await client.receive(until: "early") == "HTTP/1.1 200 Connection Established\r\n\r\nearly")
        try await client.send("\u{16}later")
        #expect(await client.receive(until: "later") == "\u{16}later")

        _ = try await sharing.service.removeDevice(id: LoopbackSharing.deviceID)
        #expect(await client.receive(until: nil).isEmpty)
        await sharing.service.stopListening()
        try await echo.close()
    }

    @Test("A port busy at boot is opened once it is free", .timeLimit(.minutes(1)))
    func opensWhenFree() async throws {
        let blocker = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(blocker.localAddress?.port)
        let directory = LoopbackSharing.directory()
        try NetworkSharingStore(directory: directory).save(.init(enabled: true, port: port, domains: ["example.com"]))
        let service = LoopbackSharing.service(directory: directory)
        let changes = service.changes()
        await service.restore()
        #expect(try await service.snapshot().issue == .portUnavailable)

        try await blocker.close()
        for await _ in changes where try await service.snapshot().listening { break }
        #expect(try await service.snapshot().port == port)
        await service.stopListening()
    }

    @Test("A TLS hello is closed at once across partial reads and repeated attempts before a PAC fetch")
    func closesTLS() async throws {
        let sharing = try await LoopbackSharing()
        // Partial first byte (0x16 alone), then second ClientHello, mirroring iOS before each PAC fetch.
        let first = try await sharing.client()
        try await first.send("\u{16}")
        #expect(await first.receive(until: nil).isEmpty)

        let second = try await sharing.client()
        try await second.send("\u{16}\u{03}\u{01}\u{00}\u{05}hello")
        #expect(await second.receive(until: nil).isEmpty)

        let pacClient = try await sharing.client()
        try await pacClient.send("GET /code HTTP/1.1\r\nHost: 127.0.0.1:\(sharing.port)\r\n\r\n")
        let pacResponse = await pacClient.receive(until: nil)
        #expect(pacResponse.contains("200 OK"))
        #expect(pacResponse.contains("FindProxyForURL"))
        await sharing.service.stopListening()
    }

    @Test("Shared domains resolve through direct UDP DNS instead of system getaddrinfo", .timeLimit(.minutes(1)))
    func resolvesViaDirectUDP() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EchoHandler()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let echoPort = try #require(echo.localAddress?.port)

        let dnsServer = try await LocalDNSServer(ip: (127, 0, 0, 1))
        let sharing = try await LoopbackSharing(
            domains: ["*.example.invalid"],
            directDNSNameservers: [.init(host: "127.0.0.1", port: dnsServer.port)]
        )

        let client = try await sharing.client()
        try await client.send("CONNECT api.example.invalid:\(echoPort) HTTP/1.1\r\n\r\nping")
        #expect(await client.receive(until: "ping") == "HTTP/1.1 200 Connection Established\r\n\r\nping")
        #expect(dnsServer.queriedNames == ["api.example.invalid"])

        await sharing.service.stopListening()
        try await dnsServer.close()
        try await echo.close()
    }

    @Test("Direct UDP DNS results still enforce admitsServer before connecting", .timeLimit(.minutes(1)))
    func refusesLoopbackFromDirectUDP() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EchoHandler()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let echoPort = try #require(echo.localAddress?.port)

        let dnsServer = try await LocalDNSServer(ip: (127, 0, 0, 1))
        let sharing = try await LoopbackSharing(
            domains: ["*.example.invalid"],
            admitsServer: { !NetworkSharingConnectionHandler.isThisMacOnly($0) },
            directDNSNameservers: [.init(host: "127.0.0.1", port: dnsServer.port)]
        )

        let client = try await sharing.client()
        try await client.send("CONNECT api.example.invalid:\(echoPort) HTTP/1.1\r\n\r\n")
        #expect(await client.receive(until: nil).contains("403 Forbidden"))
        #expect(dnsServer.queriedNames == ["api.example.invalid"])

        await sharing.service.stopListening()
        try await dnsServer.close()
        try await echo.close()
    }

    @Test("A shared host that resolves only to public addresses is refused with 502, not relayed, and is not in use", .timeLimit(.minutes(1)))
    func refusesPublicOnly() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EchoHandler()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let echoPort = try #require(echo.localAddress?.port)
        let dnsServer = try await LocalDNSServer(ip: (8, 8, 8, 8))
        let sharing = try await LoopbackSharing(
            domains: ["*.example.invalid"],
            directDNSNameservers: [.init(host: "127.0.0.1", port: dnsServer.port)]
        )

        let client = try await sharing.client()
        try await client.send("CONNECT api.example.invalid:\(echoPort) HTTP/1.1\r\n\r\n")
        let answer = await client.receive(until: nil)
        #expect(answer.hasPrefix("HTTP/1.1 502 Bad Gateway"))
        #expect(dnsServer.queriedNames == ["api.example.invalid"])
        #expect(try await sharing.service.snapshot().devices.first?.inUse == false)

        await sharing.service.stopListening()
        try await dnsServer.close()
        try await echo.close()
    }

    @Test("A device is in use once a relay reaches its server, not while one is refused or fails", .timeLimit(.minutes(1)))
    func inUseOnlyWhenRelayed() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EchoHandler()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let echoPort = try #require(echo.localAddress?.port)
        let sharing = try await LoopbackSharing()

        let refused = try await sharing.client()
        try await refused.send("CONNECT other.test:\(echoPort) HTTP/1.1\r\n\r\n")
        #expect(await refused.receive(until: nil).contains("403 Forbidden"))
        #expect(try await sharing.service.snapshot().devices.first?.inUse == false)

        let client = try await sharing.client()
        try await client.send("CONNECT 127.0.0.1:\(echoPort) HTTP/1.1\r\n\r\nping")
        #expect(await client.receive(until: "ping") == "HTTP/1.1 200 Connection Established\r\n\r\nping")
        #expect(try await sharing.service.snapshot().devices.first?.inUse == true)

        await sharing.service.stopListening()
        try await echo.close()
    }

    @Test("A network change closes active relays immediately", .timeLimit(.minutes(1)))
    func closesRelaysOnNetworkChange() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EchoHandler()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let echoPort = try #require(echo.localAddress?.port)

        let (changesStream, changesContinuation) = AsyncStream<Void>.makeStream()
        let sharing = try await LoopbackSharing(networkChanges: { changesStream })

        let client = try await sharing.client()
        try await client.send("CONNECT 127.0.0.1:\(echoPort) HTTP/1.1\r\n\r\nready")
        #expect(await client.receive(until: "ready") == "HTTP/1.1 200 Connection Established\r\n\r\nready")

        changesContinuation.yield()
        #expect(await client.receive(until: nil).isEmpty)

        changesContinuation.finish()
        await sharing.service.stopListening()
        try await echo.close()
    }

    @Test("Capture traffic proxy also resolves upstream domains through direct UDP DNS", .timeLimit(.minutes(1)))
    func captureProxyResolvesViaDirectUDP() async throws {
        let upstream = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(StaticHTTPResponseHandler())
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let upstreamPort = try #require(upstream.localAddress?.port)

        let dnsServer = try await LocalDNSServer(ip: (127, 0, 0, 1))
        let proxy = try NetworkProxyServer(
            directDNSNameservers: { [.init(host: "127.0.0.1", port: dnsServer.port)] },
            eventSink: { _ in }
        )
        let endpoint = try await proxy.start()

        let (stream, continuation) = AsyncStream<String>.makeStream()
        let clientChannel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(CollectHandler(continuation: continuation))
                }
            }
            .connect(host: endpoint.host, port: endpoint.port).get()
        let client = TextClient(channel: clientChannel, stream: stream)

        try await client.send(
            "GET http://api.example.invalid:\(upstreamPort)/ping HTTP/1.1\r\nHost: api.example.invalid:\(upstreamPort)\r\nConnection: close\r\n\r\n"
        )
        let response = await client.receive(until: "pong")
        #expect(response.contains("200 OK"))
        #expect(response.hasSuffix("pong"))
        #expect(dnsServer.queriedNames == ["api.example.invalid"])

        try? await clientChannel.close()
        await proxy.stop()
        try await dnsServer.close()
        try await upstream.close()
    }

    @Test("A name that leads to this Mac itself is refused", arguments: [
        ("127.0.0.1", true), ("::1", true), ("::ffff:127.0.0.1", true), ("169.254.1.1", true), ("fe80::1", true),
        ("0.0.0.0", true), ("10.0.0.4", false), ("2001:db8::1", false),
    ])
    func ownAddresses(address: String, isOwn: Bool) {
        #expect(NetworkSharingConnectionHandler.isThisMacOnly(address) == isOwn)
    }
}

// MARK: - Support

private final class TestClock: Sendable {
    private let now = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var date: Date { now.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }
}

private actor FakeListener: NetworkSharingListening {
    private var addresses = ["192.0.2.1"]
    private var isRunning = false
    private var takenPorts: Set<Int> = []
    private var lastClose: (@Sendable (String, String) -> Bool)?

    var boundAddresses: [String] { isRunning ? addresses : [] }
    var hasLocalNetwork: Bool { !addresses.isEmpty }

    func start(port: Int, service _: NetworkSharingService, keepsTrying: Bool) throws {
        guard !takenPorts.contains(port) else {
            if keepsTrying { return }
            throw TrailError(
                code: .hostTransportUnavailable, message: "In use.", details: [NetworkSharingListener.portInUse]
            )
        }
        isRunning = true
    }

    func stop() { isRunning = false }
    func closeRelays(where shouldClose: @escaping @Sendable (String, String) -> Bool) { lastClose = shouldClose }

    func take(_ port: Int) { takenPorts.insert(port) }
    func move(to addresses: [String]) { self.addresses = addresses }
    func closes(_ deviceID: String, _ host: String) -> Bool { lastClose?(deviceID, host) ?? false }
}

private struct Fixture {
    let directory: URL
    let clock: TestClock
    let listener = FakeListener()
    let service: NetworkSharingService

    init(
        directory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("network-sharing-\(UUID().uuidString)", isDirectory: true),
        clock: TestClock = TestClock(), useGrace: Duration = .zero
    ) throws {
        self.directory = directory
        self.clock = clock
        service = NetworkSharingService(
            directory: directory, listener: listener, useGrace: useGrace, now: { clock.date },
            resolveName: { _ in "Ada's phone" }, localHostName: { "ada-mac.local" }
        )
    }

    static func sharing() async throws -> Fixture {
        let fixture = try Fixture()
        _ = try await fixture.service.addDomain("example.com")
        _ = try await fixture.service.setEnabled(true)
        return fixture
    }

    func rebooted() -> Fixture { try! Fixture(directory: directory, clock: clock) }

    func invitationPath() async throws -> String {
        let url = try #require(URL(string: try await service.startInvitation().url))
        return url.path
    }

    /// Opens an invitation as a browser; the device's code.
    func addDevice(
        from source: String, userAgent: String = "Mozilla/5.0 (iPhone)", cookie: String? = nil
    ) async throws -> String {
        let location = try await location(invitationPath(), from: source, userAgent: userAgent, cookie: cookie)
        return String(location.dropFirst("/setup/".count))
    }

    func text(
        _ path: String, from source: String, browser: Bool = false, userAgent: String = "Mozilla/5.0 (iPhone)",
        language: String = "en", mac: String = "192.0.2.1", cookie: String? = nil
    ) async throws -> String {
        let head = "GET \(path) HTTP/1.1\r\nHost: \(mac):7412\r\nUser-Agent: \(userAgent)\r\n"
            + "Accept: \(browser ? "text/html" : "*/*")\r\nAccept-Language: \(language)"
            + (cookie.map { "\r\nCookie: a=b; \(NetworkSharingRequest.deviceCookie)=\($0)" } ?? "")
        let request = try #require(NetworkSharingRequest(head: Array(head.utf8)))
        guard case let .respond(bytes) = await service.answer(request, source: source, host: "192.0.2.1") else {
            Issue.record("Expected an answer, not a relay")
            return ""
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func location(
        _ path: String, from source: String, browser: Bool = true, userAgent: String = "Mozilla/5.0 (iPhone)",
        cookie: String? = nil
    ) async throws -> String {
        let answer = try await text(path, from: source, browser: browser, userAgent: userAgent, cookie: cookie)
        let line = try #require(answer.components(separatedBy: "\r\n").first { $0.hasPrefix("Location: ") })
        return String(line.dropFirst("Location: ".count))
    }

    /// The device a tunnel is relayed for; nil when it is refused.
    func connect(_ host: String, from source: String) async -> String? {
        guard let request = NetworkSharingRequest(head: Array("CONNECT \(host):443 HTTP/1.1".utf8)),
              case let .relay(deviceID, _, 443, nil) = await service.answer(request, source: source, host: "192.0.2.1")
        else { return nil }
        return deviceID
    }
}

/// The real listener on loopback, with a device already set up there.
private struct LoopbackSharing {
    static let deviceID = "share-test"
    let service: NetworkSharingService
    let port: Int

    static func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("network-sharing-\(UUID().uuidString)", isDirectory: true)
    }

    static func service(
        directory: URL,
        networkChanges: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        admitsServer: @escaping @Sendable (String) -> Bool = { _ in true },
        directDNSNameservers: [NetworkDirectDNS.Nameserver] = []
    ) -> NetworkSharingService {
        NetworkSharingService(
            directory: directory,
            listener: NetworkSharingListener(
                listenAddresses: { [RemoteListenAddress(address: "127.0.0.1")] },
                networkChanges: networkChanges,
                admitsServer: admitsServer,
                retryDelay: .milliseconds(10),
                changeDebounce: .zero,
                directDNSNameservers: { directDNSNameservers }
            )
        )
    }

    init(
        domains: [String] = ["127.0.0.1"],
        networkChanges: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
        admitsServer: @escaping @Sendable (String) -> Bool = { _ in true },
        directDNSNameservers: [NetworkDirectDNS.Nameserver] = []
    ) async throws {
        let directory = Self.directory()
        // A port the system says is free now; the service takes the next one if that changed.
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let free = try #require(probe.localAddress?.port)
        try await probe.close()
        try NetworkSharingStore(directory: directory).save(.init(
            port: free, domains: domains,
            devices: [.init(
                id: Self.deviceID, code: "code", kind: .iphone, addedAt: Date(), host: "127.0.0.1", port: free,
                ipAddress: "127.0.0.1", lastUsedAt: Date()
            )]
        ))
        service = Self.service(
            directory: directory,
            networkChanges: networkChanges,
            admitsServer: admitsServer,
            directDNSNameservers: directDNSNameservers
        )
        port = try await service.setEnabled(true).port
    }

    func client() async throws -> TextClient {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(CollectHandler(continuation: continuation))
                }
            }
            .connect(host: "127.0.0.1", port: port).get()
        return TextClient(channel: channel, stream: stream)
    }
}

private struct TextClient {
    let channel: any Channel
    let stream: AsyncStream<String>

    func send(_ text: String) async throws { try await channel.writeAndFlush(ByteBuffer(string: text)) }

    /// What arrives up to `end`; with nil, all of it until the other side closes.
    func receive(until end: String?) async -> String {
        var text = ""
        for await chunk in stream {
            text += chunk
            if let end, text.hasSuffix(end) { break }
        }
        return text
    }
}

private final class CollectHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let continuation: AsyncStream<String>.Continuation
    init(continuation: AsyncStream<String>.Continuation) { self.continuation = continuation }
    func channelRead(context _: ChannelHandlerContext, data: NIOAny) {
        continuation.yield(String(buffer: unwrapInboundIn(data)))
    }
    func channelInactive(context _: ChannelHandlerContext) { continuation.finish() }
    func errorCaught(context: ChannelHandlerContext, error _: any Error) { context.close(promise: nil) }
}

private final class EchoHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

private final class StaticHTTPResponseHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    func channelRead(context: ChannelHandlerContext, data _: NIOAny) {
        let reply = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\npong"
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply))).whenComplete { _ in
            context.close(promise: nil)
        }
    }
}

/// Minimal local UDP DNS server returning a CNAME + A answer for every query it receives.
private final class LocalDNSServer: Sendable {
    let channel: any Channel
    let port: Int
    private let log: QueryLog

    var queriedNames: [String] { log.names }

    init(ip: (UInt8, UInt8, UInt8, UInt8)) async throws {
        let storage = QueryLog()
        let channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Handler(ip: ip, log: storage))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.channel = channel
        guard let port = channel.localAddress?.port else {
            try await channel.close()
            throw NetworkDirectDNS.QueryError.channelClosed
        }
        self.port = port
        self.log = storage
    }

    func close() async throws {
        try await channel.close()
    }

    private final class QueryLog: Sendable {
        private let entries = Mutex<[String]>([])
        var names: [String] { entries.withLock { $0 } }
        func append(_ name: String) { entries.withLock { $0.append(name) } }
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        typealias OutboundOut = AddressedEnvelope<ByteBuffer>

        let ip: (UInt8, UInt8, UInt8, UInt8)
        let log: QueryLog

        init(ip: (UInt8, UInt8, UInt8, UInt8), log: QueryLog) {
            self.ip = ip
            self.log = log
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let envelope = unwrapInboundIn(data)
            let bytes = Array(envelope.data.readableBytesView)
            guard bytes.count >= 12,
                  let (qname, _) = try? NetworkDirectDNS.decodeName(in: bytes, startingAt: 12)
            else { return }
            let qid = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
            log.append(qname)
            let response = NetworkDirectDNSTests.makeCNAMEChainResponse(
                transactionID: qid,
                questionHost: qname,
                cnameTarget: "resolved.example.invalid",
                ip: ip
            )
            let reply = AddressedEnvelope(
                remoteAddress: envelope.remoteAddress,
                data: ByteBuffer(bytes: response)
            )
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
    }
}
