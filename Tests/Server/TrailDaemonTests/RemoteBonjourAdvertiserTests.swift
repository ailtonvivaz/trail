import Foundation
import TrailLogging
import Testing
#if canImport(dnssd)
import dnssd
#endif
@testable import TrailDaemon

@Suite("Remote listener Bonjour announcement")
struct RemoteBonjourAdvertiserTests {
    @Test("The TXT record carries the daemon ID, an 8-byte fingerprint prefix and the protocol, nothing else")
    func txtEntries() {
        let announcement = RemoteBonjourAdvertiser.Announcement(
            name: "Mac",
            port: 7411,
            daemonID: "d1",
            fingerprint: String(repeating: "ab", count: 32),
            protocolVersion: DaemonWireProtocol.currentText
        )
        let entries = announcement.txtEntries.map { "\($0.key)=\($0.value)" }
        #expect(entries == ["id=d1", "fp=abababababababab", "pv=\(DaemonWireProtocol.currentText)", "np=0"])
    }

    @Test("np says whether a nearby pairing request is accepted now")
    func nearbyEntry() {
        var announcement = RemoteBonjourAdvertiser.Announcement(
            name: "Mac", port: 7411, daemonID: "d1", fingerprint: String(repeating: "ab", count: 32),
            protocolVersion: DaemonWireProtocol.currentText, nearbyPairing: true
        )
        #expect(announcement.txtEntries.map { "\($0.key)=\($0.value)" }.last == "np=1")
        announcement.nearbyPairing = false
        #expect(announcement.txtEntries.map { "\($0.key)=\($0.value)" }.last == "np=0")
    }

    @Test("Each TXT entry is a length byte followed by key=value")
    func txtWireFormat() {
        let bytes = RemoteBonjourAdvertiser.txtRecord([("id", "d1"), ("pv", "1.101")])
        #expect(bytes == [5] + Array("id=d1".utf8) + [8] + Array("pv=1.101".utf8))
    }

    /// Live mDNS, so opt-in (`TRAIL_LIVE_BONJOUR=1`): announces, resolves it with `dns-sd`, withdraws.
    @Test(
        "The announcement resolves on the local network with its port and TXT record",
        .enabled(if: ProcessInfo.processInfo.environment["TRAIL_LIVE_BONJOUR"] == "1")
    )
    func liveAnnouncementResolves() throws {
        let name = "Trail Test \(UUID().uuidString.prefix(6))"
        let advertiser = RemoteBonjourAdvertiser(logger: TrailLogger(.daemon, "tests"))
        advertiser.advertise(.init(
            name: name,
            port: 47321,
            daemonID: "d1",
            fingerprint: String(repeating: "cd", count: 32),
            protocolVersion: DaemonWireProtocol.currentText
        ))
        defer { advertiser.withdraw() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
        process.arguments = ["-L", name, RemoteBonjourAdvertiser.serviceType, "local"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        Thread.sleep(forTimeInterval: 3)
        process.terminate()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(text.contains(":47321"))
        #expect(text.contains("id=d1"))
        #expect(text.contains("fp=cdcdcdcdcdcdcdcd"))
        #expect(text.contains("pv=1.101"))
    }

    @Test("A Local Network denial is reported until a registration succeeds, and a reset clears it")
    func localNetworkDenialFollowsTheReplies() {
        #if canImport(dnssd)
        let replies = RemoteBonjourAdvertiser.Replies(logger: TrailLogger(.daemon, "remote-access-test"))
        var retries = 0
        replies.onDenied = { retries += 1 }
        #expect(!replies.denied)

        replies.received(Int32(kDNSServiceErr_PolicyDenied), name: "Mac")
        #expect(replies.denied)
        #expect(retries == 1)
        replies.received(Int32(kDNSServiceErr_PolicyDenied), name: "Mac")
        #expect(retries == 2)

        // Another failure is not a denial and leaves the state alone.
        replies.received(Int32(kDNSServiceErr_NameConflict), name: "Mac")
        #expect(replies.denied)

        replies.received(Int32(kDNSServiceErr_NoError), name: "Mac")
        #expect(!replies.denied)

        replies.received(Int32(kDNSServiceErr_PolicyDenied), name: "Mac")
        replies.reset()
        #expect(!replies.denied)
        #endif
    }

    @Test("Nothing announced is never denied")
    func withdrawnIsNotDenied() {
        let advertiser = RemoteBonjourAdvertiser(logger: TrailLogger(.daemon, "remote-access-test"))
        #expect(!advertiser.localNetworkDenied)
        advertiser.withdraw()
        #expect(!advertiser.localNetworkDenied)
    }
}
