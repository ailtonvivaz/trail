#if !os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Hummingbird
import Logging
import Testing
@testable import TrailDaemon

@Suite("Caller cancellation middleware", .timeLimit(.minutes(1)))
struct DaemonCallerCancellationMiddlewareTests {
    private actor Probe {
        private(set) var started = false
        private(set) var cancelled = false
        private var startWaiters: [CheckedContinuation<Void, Never>] = []
        private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

        func start() {
            started = true
            startWaiters.forEach { $0.resume() }
            startWaiters = []
        }

        func cancel() {
            cancelled = true
            cancelWaiters.forEach { $0.resume() }
            cancelWaiters = []
        }

        func waitUntilStarted() async {
            guard !started else { return }
            await withCheckedContinuation { startWaiters.append($0) }
        }

        func waitUntilCancelled() async {
            guard !cancelled else { return }
            await withCheckedContinuation { cancelWaiters.append($0) }
        }
    }

    @Test("a wait stops when its caller hangs up; other routes keep running")
    func cancelsWaits() async throws {
        let waitProbe = Probe()
        let otherProbe = Probe()
        let router = Router()
        router.add(middleware: DaemonCallerCancellationMiddleware())
        router.post("/v0/synchronization-waits") { request, _ -> String in
            _ = try await request.body.collect(upTo: 1 << 16)
            await waitProbe.start()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                await waitProbe.cancel()
                throw error
            }
            return "late"
        }
        router.post("/v0/device-starts") { request, _ -> String in
            _ = try await request.body.collect(upTo: 1 << 16)
            await otherProbe.start()
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                await otherProbe.cancel()
                throw error
            }
            return "done"
        }

        let (ports, portSink) = AsyncStream<Int>.makeStream()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            onServerRunning: { channel in portSink.yield(channel.localAddress?.port ?? 0) },
            logger: Logger(label: "dev.trail.tests.cancellation") { _ in SwiftLogNoOpLogHandler() }
        )
        let server = Task { try await app.runService() }
        defer { server.cancel() }
        var iterator = ports.makeAsyncIterator()
        let port = try #require(await iterator.next())

        let wait = Self.post(port: port, path: "/v0/synchronization-waits")
        await waitProbe.waitUntilStarted()
        wait.cancel()
        await waitProbe.waitUntilCancelled()
        #expect(await waitProbe.cancelled)

        let start = Self.post(port: port, path: "/v0/device-starts")
        await otherProbe.waitUntilStarted()
        start.cancel()
        // "Nothing happens" has no signal: a window of 1.5x the handler's own 200 ms, enough for the
        // hang-up to reach the server, which would cancel a wait inside a millisecond or two.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await otherProbe.cancelled == false)
    }

    private static func post(port: Int, path: String) -> URLSessionDataTask {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let task = URLSession.shared.dataTask(with: request) { _, _, _ in }
        task.resume()
        return task
    }
}
#endif
