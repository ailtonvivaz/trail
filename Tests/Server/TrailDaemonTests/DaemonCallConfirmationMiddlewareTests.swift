#if !os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Hummingbird
import Logging
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Call confirmation middleware", .timeLimit(.minutes(1)))
struct DaemonCallConfirmationMiddlewareTests {
    @Test("Trail-Confirm: true reaches the handler as SessionCallConfirmation.isConfirmed; anything else does not")
    func headerBecomesTaskLocal() async throws {
        let router = Router()
        router.add(middleware: DaemonCallConfirmationMiddleware())
        router.post("/v0/probe") { _, _ -> String in
            // Read where a provider would: after an await hop.
            await Task.yield()
            return SessionCallConfirmation.isConfirmed ? "confirmed" : "unconfirmed"
        }

        let (ports, portSink) = AsyncStream<Int>.makeStream()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            onServerRunning: { channel in portSink.yield(channel.localAddress?.port ?? 0) },
            logger: Logger(label: "dev.trail.tests.confirmation") { _ in SwiftLogNoOpLogHandler() }
        )
        let server = Task { try await app.runService() }
        defer { server.cancel() }
        var iterator = ports.makeAsyncIterator()
        let port = try #require(await iterator.next())

        #expect(try await Self.post(port: port, confirm: "true") == "confirmed")
        #expect(try await Self.post(port: port, confirm: nil) == "unconfirmed")
        #expect(try await Self.post(port: port, confirm: "false") == "unconfirmed")
        #expect(try await Self.post(port: port, confirm: "yes") == "unconfirmed")
    }

    private static func post(port: Int, confirm: String?) async throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v0/probe")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let confirm { request.setValue(confirm, forHTTPHeaderField: "Trail-Confirm") }
        let (data, _) = try await URLSession.shared.data(for: request)
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
