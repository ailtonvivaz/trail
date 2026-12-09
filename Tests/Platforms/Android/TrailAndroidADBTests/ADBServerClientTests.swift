import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import TrailAndroidADB

/// A local server that answers each connection with a scripted adb conversation.
private final class FakeADBServer: Sendable {
    typealias Connection = NIOAsyncChannel<ByteBuffer, ByteBuffer>
    typealias Script = @Sendable (
        _ requests: ScriptedRequests,
        _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    ) async throws -> Void

    let port: Int
    private let listener: NIOAsyncChannel<Connection, Never>
    private let task: Task<Void, Never>

    init(script: @escaping Script) async throws {
        listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0) { child in
                child.eventLoop.makeCompletedFuture {
                    try Connection(wrappingChannelSynchronously: child)
                }
            }
        port = listener.channel.localAddress?.port ?? 0
        let listener = listener
        task = Task {
            do {
                try await listener.executeThenClose { inbound in
                    try await withThrowingDiscardingTaskGroup { group in
                        for try await connection in inbound {
                            group.addTask {
                                try? await connection.executeThenClose { input, output in
                                    try await script(ScriptedRequests(input), output)
                                }
                            }
                        }
                    }
                }
            } catch {}
        }
    }

    func stop() async {
        task.cancel()
        try? await listener.channel.close()
    }

    var client: ADBServerClient {
        ADBServerClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: port))
    }
}

/// Reads length-prefixed requests the client sends.
private final class ScriptedRequests: @unchecked Sendable {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    private var buffer = Data()

    init(_ inbound: NIOAsyncChannelInboundStream<ByteBuffer>) {
        iterator = inbound.makeAsyncIterator()
    }

    func next() async throws -> String {
        while buffer.count < 4 { try await fill() }
        let length = ADBWire.decodeLength(buffer.prefix(4)) ?? 0
        while buffer.count < 4 + length { try await fill() }
        defer { buffer = Data(buffer.dropFirst(4 + length)) }
        return String(decoding: buffer.dropFirst(4).prefix(length), as: UTF8.self)
    }

    private func fill() async throws {
        guard let chunk = try await iterator.next() else { throw CancellationError() }
        buffer.append(contentsOf: chunk.readableBytesView)
    }
}

private func send(_ text: String, _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>) async throws {
    try await outbound.write(ByteBuffer(string: text))
}

private func frame(_ text: String) -> String {
    String(format: "%04x", Data(text.utf8).count) + text
}

@Suite("adb server client", .serialized, .timeLimit(.minutes(1)))
struct ADBServerClientTests {
    @Test("host:version answers OKAY and a hex payload")
    func readsServerVersion() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:version")
            try await send("OKAY" + frame("0029"), out)
        }
        defer { Task { await server.stop() } }
        #expect(try await server.client.serverVersion() == 41)
    }

    @Test("FAIL carries the server's reason")
    func surfacesFailure() async throws {
        let server = try await FakeADBServer { requests, out in
            _ = try await requests.next()
            try await send("FAIL" + frame("device unauthorized."), out)
        }
        defer { Task { await server.stop() } }
        await #expect(throws: ADBServerError.failed(service: "host:transport:TES", reason: "device unauthorized.")) {
            _ = try await server.client.shell(serial: "TES", command: "getprop")
        }
    }

    @Test("shell binds the transport, then streams raw output until the device closes")
    func runsShell() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:transport:TESTSERIAL01")
            try await send("OKAY", out)
            #expect(try await requests.next() == "shell:getprop ro.serialno")
            try await send("OKAY", out)
            try await send("TESTSE", out)
            try await send("RIAL01\r\n", out)
        }
        defer { Task { await server.stop() } }
        let output = try await server.client.shell(serial: "TESTSERIAL01", command: "getprop ro.serialno")
        #expect(String(decoding: output, as: UTF8.self) == "TESTSERIAL01\r\n")
    }

    @Test("shell output above the limit fails instead of growing")
    func boundsShellOutput() async throws {
        let server = try await FakeADBServer { requests, out in
            _ = try await requests.next(); try await send("OKAY", out)
            _ = try await requests.next(); try await send("OKAY", out)
            try await send(String(repeating: "x", count: 64), out)
        }
        defer { Task { await server.stop() } }
        await #expect(throws: ADBServerError.outputLimitExceeded(limit: 16)) {
            _ = try await server.client.shell(serial: "s", command: "c", maximumOutputBytes: 16)
        }
    }

    @Test("track-devices yields each full list and ends when the server goes away")
    func tracksDevices() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:track-devices-l")
            try await send("OKAY", out)
            try await send(frame("TESTSERIAL01 unauthorized usb:1 transport_id:44\n"), out)
            let second = frame("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44\n")
            try await send(String(second.prefix(7)), out)
            try await send(String(second.dropFirst(7)) + frame(""), out)
        }
        defer { Task { await server.stop() } }
        var updates: [[ADBDeviceEntry]] = []
        do {
            for try await update in server.client.trackDevices() { updates.append(update) }
            Issue.record("the stream should end with an error")
        } catch let error as ADBServerError {
            #expect(error == .closed(service: "host:track-devices-l"))
        }
        #expect(updates.map { $0.map(\.state) } == [[.unauthorized], [.device], []])
    }

    @Test("Nothing listening is serverUnavailable")
    func reportsMissingServer() async throws {
        let server = try await FakeADBServer { _, _ in }
        let port = server.port
        await server.stop()
        try await Task.sleep(nanoseconds: 50_000_000)
        let client = ADBServerClient(endpoint: ADBServerEndpoint(host: "127.0.0.1", port: port))
        await #expect(throws: ADBServerError.serverUnavailable(port: port)) {
            _ = try await client.serverVersion()
        }
    }

    @Test("A silent server times out")
    func timesOut() async throws {
        let server = try await FakeADBServer { requests, _ in
            _ = try await requests.next()
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        defer { Task { await server.stop() } }
        await #expect(throws: ADBServerError.timedOut(service: "host:version")) {
            _ = try await server.client.hostQuery("host:version", timeoutNanoseconds: 100_000_000)
        }
    }
}

@Suite("adb server client: pairing and Wi-Fi connection", .serialized, .timeLimit(.minutes(1)))
struct ADBServerClientPairingTests {
    private static let address = ADBHostAddress("192.0.2.117:41789")!

    @Test("pair sends the secret inside the service name and parses the guid")
    func pairs() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:pair:347291:192.0.2.117:41789")
            try await send(
                "OKAY" + frame("Successfully paired to 192.0.2.117:41789 [guid=adb-TESTSERIAL01-aBcDeF]"),
                out
            )
        }
        defer { Task { await server.stop() } }
        let secret = try #require(ADBPairingSecret("347291"))
        let outcome = try await server.client.pair(address: Self.address, secret: secret)
        #expect(outcome == .paired(guid: "adb-TESTSERIAL01-aBcDeF", serialNumber: "TESTSERIAL01"))
    }

    @Test("disconnect(target:) sends the raw service, such as an mDNS service name")
    func disconnectTargetSendsRawService() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:disconnect:adb-X._adb-tls-connect._tcp")
            try await send("OKAY" + frame("disconnected adb-X._adb-tls-connect._tcp"), out)
        }
        defer { Task { await server.stop() } }
        let outcome = try await server.client.disconnect(target: "adb-X._adb-tls-connect._tcp")
        #expect(outcome == .disconnected)
    }

    @Test("A refusal is an outcome, with adb's own reason")
    func rejectedPairing() async throws {
        let server = try await FakeADBServer { requests, out in
            _ = try await requests.next()
            try await send("OKAY" + "FAIL" + frame("Failed: Wrong password or invalid/expired pairing code"), out)
        }
        defer { Task { await server.stop() } }
        let secret = try #require(ADBPairingSecret("000000"))
        let outcome = try await server.client.pair(address: Self.address, secret: secret)
        #expect(outcome == .rejected(reason: "Wrong password or invalid/expired pairing code"))
    }

    @Test("An adb error from pair names the service host:pair, never the secret")
    func errorsDoNotCarryTheSecret() async throws {
        let server = try await FakeADBServer { requests, out in
            _ = try await requests.next()
            try await send("FAIL" + frame("pairing is not available"), out)
        }
        defer { Task { await server.stop() } }
        let secret = try #require(ADBPairingSecret("347291"))
        do {
            _ = try await server.client.pair(address: Self.address, secret: secret)
            Issue.record("pair should fail")
        } catch let error as ADBServerError {
            #expect(error == .failed(service: "host:pair", reason: "pairing is not available"))
            #expect(!String(describing: error).contains("347291"))
        }
    }

    @Test("A silent server times pair out under the redacted name")
    func timeoutDoesNotCarryTheSecret() async throws {
        let server = try await FakeADBServer { requests, _ in
            _ = try await requests.next()
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        defer { Task { await server.stop() } }
        do {
            _ = try await server.client.hostQuery(
                "host:pair:347291:192.0.2.117:41789",
                redactedAs: "host:pair",
                timeoutNanoseconds: 100_000_000
            )
            Issue.record("the query should time out")
        } catch let error as ADBServerError {
            #expect(error == .timedOut(service: "host:pair"))
        }
    }

    @Test("connect and disconnect send the validated address")
    func connectsAndDisconnects() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:connect:192.0.2.117:41789")
            try await send("OKAY" + frame("connected to 192.0.2.117:41789"), out)
        }
        defer { Task { await server.stop() } }
        #expect(try await server.client.connect(address: Self.address) == .connected(alreadyConnected: false))

        let second = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:disconnect:192.0.2.117:41789")
            try await send("OKAY" + frame("disconnected 192.0.2.117:41789"), out)
        }
        defer { Task { await second.stop() } }
        #expect(try await second.client.disconnect(address: Self.address) == .disconnected)
    }

    @Test("mdns check and services")
    func mdns() async throws {
        let server = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:mdns:check")
            try await send("OKAY" + frame("mdns daemon version [Openscreen discovery 0.0.0]"), out)
        }
        defer { Task { await server.stop() } }
        #expect(try await server.client.isMDNSRunning())

        let listing = try await FakeADBServer { requests, out in
            #expect(try await requests.next() == "host:mdns:services")
            try await send(
                "OKAY" + frame(
                    "List of discovered mdns services\ntrail-1a2b3c4d\t_adb-tls-pairing._tcp.\t192.0.2.117:41789\n"
                ),
                out
            )
        }
        defer { Task { await listing.stop() } }
        let services = try await listing.client.mdnsServices()
        #expect(services.map(\.instance) == ["trail-1a2b3c4d"])
        #expect(services.first?.isPairing == true)
    }
}

/// Talks to the real adb server. Opt-in: needs adb running and, for the shell check, one device.
@Suite(
    "adb server client (live)",
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_ADB_SERVER_LIVE"] == "1"),
    .timeLimit(.minutes(1))
)
struct ADBServerClientLiveTests {
    @Test("Reads version, devices, and the serial number of every usable transport")
    func readsRealServer() async throws {
        let client = ADBServerClient()
        #expect(try await client.serverVersion() > 0)
        for entry in try await client.devices() where entry.state == .device {
            let serial = try await client.shell(serial: entry.serial, command: "getprop ro.serialno")
            #expect(!String(decoding: serial, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
