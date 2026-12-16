import Foundation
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
        ("*.example.com.", "example.com"),
        ("localhost", nil), ("192.0.2.10", nil), ("", nil), ("a..b", nil), ("-a.example.com", nil),
        ("exa mple.com", nil), ("example.com\"];alert(1)", nil),
    ] as [(String, String?)])
    func normalizes(text: String, domain: String?) {
        #expect(NetworkSharingDomains.normalized(text) == domain)
    }

    @Test("A domain covers itself and its subdomains, not names that only end alike")
    func covers() {
        let domains = ["example.com"]
        #expect(NetworkSharingDomains.cover("example.com", domains: domains))
        #expect(NetworkSharingDomains.cover("API.Example.com.", domains: domains))
        #expect(!NetworkSharingDomains.cover("badexample.com", domains: domains))
        #expect(!NetworkSharingDomains.cover("example.com.evil.test", domains: domains))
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
        let code = try await fixture.addDevice(from: Self.phone)
        #expect(await fixture.connect("api.example.com", from: Self.phone) == nil)

        let file = try await fixture.text("/\(code)", from: Self.phone)
        #expect(file.contains(#"var domains = ["example.com"];"#))
        #expect(file.contains("PROXY \(Self.mac):\(NetworkSharingService.defaultPort); DIRECT"))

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
        #expect(file.contains("PROXY ada-mac.local:\(NetworkSharingService.defaultPort); DIRECT"))
        await fixture.listener.move(to: ["192.0.2.2"])
        #expect(try await fixture.service.snapshot().devices.first?.addressChanged == false)
        // Only this Mac's own name goes into the file, never whatever the request says.
        #expect(try await fixture.text("/\(code)", from: Self.phone, mac: "evil.test").contains("PROXY \(Self.mac):"))
    }

    @Test("A device is in use while it has a relay open, and each change is announced", .timeLimit(.minutes(1)))
    func announcesUse() async throws {
        let fixture = try await Fixture.sharing()
        let code = try await fixture.addDevice(from: Self.phone)
        let stream = fixture.service.changes()
        _ = try await fixture.text("/\(code)", from: Self.phone)
        let id = try #require(await fixture.connect("example.com", from: Self.phone))
        // In use when it fetched its file, until the grace ends.
        for await _ in stream where try await fixture.service.snapshot().devices.first?.inUse == false { break }

        var changes = fixture.service.changes().makeAsyncIterator()
        #expect(await fixture.service.relayOpened(deviceID: id, host: "example.com"))
        await changes.next()
        #expect(try await fixture.service.snapshot().devices.first?.inUse == true)
        await fixture.service.relayClosed(deviceID: id)
        await changes.next()
        #expect(try await fixture.service.snapshot().devices.first?.inUse == false)
        #expect(await !fixture.service.relayOpened(deviceID: id, host: "other.test"))
    }

    @Test("A device is in use once its Wi-Fi settings have the address, and stays so between connections")
    func staysInUse() async throws {
        let fixture = try Fixture(useGrace: .seconds(600))
        _ = try await fixture.service.addDomain("example.com")
        _ = try await fixture.service.setEnabled(true)
        let code = try await fixture.addDevice(from: Self.phone)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == false)
        _ = try await fixture.text("/\(code)", from: Self.phone)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == true)
        let id = try #require(await fixture.connect("example.com", from: Self.phone))
        #expect(await fixture.service.relayOpened(deviceID: id, host: "example.com"))
        await fixture.service.relayClosed(deviceID: id)
        #expect(try await fixture.service.snapshot().devices.first?.inUse == true)
        #expect(try await fixture.service.setEnabled(false).devices.first?.inUse == false)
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

    @Test("A TLS hello is closed at once, so iOS goes on to http without waiting")
    func closesTLS() async throws {
        let sharing = try await LoopbackSharing()
        let client = try await sharing.client()
        try await client.send("\u{16}\u{03}\u{01}")
        #expect(await client.receive(until: nil).isEmpty)
        await sharing.service.stopListening()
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
        let head = "GET \(path) HTTP/1.1\r\nHost: \(mac):7341\r\nUser-Agent: \(userAgent)\r\n"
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

    static func service(directory: URL) -> NetworkSharingService {
        NetworkSharingService(
            directory: directory,
            listener: NetworkSharingListener(
                listenAddresses: { [RemoteListenAddress(address: "127.0.0.1")] },
                networkChanges: { AsyncStream { $0.finish() } },
                admitsServer: { _ in true }, retryDelay: .milliseconds(10)
            )
        )
    }

    init() async throws {
        let directory = Self.directory()
        // A port the system says is free now; the service takes the next one if that changed.
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let free = try #require(probe.localAddress?.port)
        try await probe.close()
        try NetworkSharingStore(directory: directory).save(.init(
            port: free, domains: ["127.0.0.1"],
            devices: [.init(
                id: Self.deviceID, code: "code", kind: .iphone, addedAt: Date(), host: "127.0.0.1", port: free,
                ipAddress: "127.0.0.1", lastUsedAt: Date()
            )]
        ))
        service = Self.service(directory: directory)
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
