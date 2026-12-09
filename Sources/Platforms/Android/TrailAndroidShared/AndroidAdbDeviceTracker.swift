import Foundation
import TrailRuntime

/// Follows the adb server's device list as it changes: `host:track-devices-l` on the server's
/// smart socket (127.0.0.1:5037, or `ANDROID_ADB_SERVER_PORT`). The server answers `OKAY`, then
/// sends the whole list (4 hex digits of length, then the text) right away and again on every
/// change: a device that appears, leaves, or goes from `offline` to `device`.
///
/// No process is spawned. When the server is not running or goes away, the tracker reconnects
/// with a backoff; it never starts the server (Trail's own `adb` commands do). Meanwhile the
/// consumer's safety interval is what notices changes.
public struct AndroidAdbDeviceTracker: Sendable {
    public struct Backoff: Sendable {
        public var initialNanoseconds: UInt64
        public var maximumNanoseconds: UInt64

        public init(initialNanoseconds: UInt64 = 500_000_000, maximumNanoseconds: UInt64 = 2_000_000_000) {
            self.initialNanoseconds = initialNanoseconds
            self.maximumNanoseconds = maximumNanoseconds
        }
    }

    public static let defaultServerPort = 5037
    static let trackRequest = "host:track-devices-l"
    /// A device list is a few lines; anything past this is not adb.
    static let maximumPayloadBytes = 64 * 1_024

    private let host: String
    private let port: Int
    private let connector: any AndroidRunnerSocketConnecting
    private let backoff: Backoff
    private let log: @Sendable (String) -> Void

    /// `log` receives the tracker's diagnostics (connection lost, server absent); the daemon
    /// writes them at debug level.
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        backoff: Backoff = Backoff(),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.init(
            host: "127.0.0.1",
            port: Self.serverPort(environment: environment),
            connector: NIOAndroidRunnerSocketConnector(),
            backoff: backoff,
            log: log
        )
    }

    init(
        host: String,
        port: Int,
        connector: any AndroidRunnerSocketConnecting,
        backoff: Backoff,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.host = host
        self.port = port
        self.connector = connector
        self.backoff = backoff
        self.log = log
    }

    /// The port adb itself uses: `ANDROID_ADB_SERVER_PORT` when it is a valid port, else 5037.
    static func serverPort(environment: [String: String]) -> Int {
        guard let raw = environment["ANDROID_ADB_SERVER_PORT"],
              let port = Int(raw.trimmingCharacters(in: .whitespaces)),
              (1 ... Int(UInt16.max)).contains(port)
        else { return defaultServerPort }
        return port
    }

    /// Yields once per change of the device list (latest-only), including the first list of each
    /// connection when it differs from the last one seen. Dropping the stream ends the tracking
    /// and closes the socket.
    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { await run(continuation) }
        continuation.onTermination = { @Sendable _ in task.cancel() }
        return stream
    }

    private func run(_ continuation: AsyncStream<Void>.Continuation) async {
        var delay = backoff.initialNanoseconds
        var lastList: String?
        while !Task.isCancelled {
            do {
                try await track { list in
                    // A connection that delivered a list is healthy: the next loss starts over.
                    delay = backoff.initialNanoseconds
                    guard list != lastList else { return }
                    lastList = list
                    continuation.yield()
                }
            } catch is CancellationError {
                break
            } catch {
                log("adb device tracking on port \(port) stopped; retrying in \(delay / 1_000_000) ms: \(error)")
                // The server may be gone: the last list is stale. Forget it and signal once so
                // the consumer re-reads the real state instead of keeping an old list.
                if lastList != nil {
                    lastList = nil
                    continuation.yield()
                }
            }
            guard !Task.isCancelled else { break }
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                break // Cancelled: the consumer dropped the stream.
            }
            delay = delay >= backoff.maximumNanoseconds / 2 ? backoff.maximumNanoseconds : delay * 2
        }
        continuation.finish()
    }

    /// One connection: returns only by throwing (closed, refused, refused request, cancelled).
    private func track(_ received: (String) -> Void) async throws {
        let socket = try await connector.connect(host: host, port: port)
        do {
            try await socket.write(Self.request(Self.trackRequest))
            let status = try await Self.readExactly(4, from: socket)
            guard status == Data("OKAY".utf8) else {
                // `FAIL` carries its reason as one more block.
                var reason = String(decoding: status, as: UTF8.self)
                do {
                    let detail = try await Self.readBlock(from: socket)
                    reason += ": " + detail
                } catch {
                    log("adb refused device tracking without a readable reason: \(error)")
                }
                throw AndroidAdbDeviceTrackerError.refused(reason)
            }
            while true {
                let list = try await Self.readBlock(from: socket)
                received(list)
            }
        } catch {
            await close(socket)
            throw error
        }
    }

    private func close(_ socket: any AndroidRunnerSocket) async {
        do {
            try await socket.close()
        } catch {
            log("adb device tracking socket did not close cleanly: \(error)")
        }
    }

    /// adb's smart-socket request: the length as 4 hex digits, then the text.
    static func request(_ command: String) -> Data {
        let body = Data(command.utf8)
        return Data(String(format: "%04x", body.count).utf8) + body
    }

    /// One length-prefixed block of text.
    static func readBlock(from socket: any AndroidRunnerSocket) async throws -> String {
        let header = try await readExactly(4, from: socket)
        guard let length = Int(String(decoding: header, as: UTF8.self), radix: 16),
              length >= 0, length <= maximumPayloadBytes
        else {
            throw AndroidAdbDeviceTrackerError.malformedLength(String(decoding: header, as: UTF8.self))
        }
        guard length > 0 else { return "" }
        let payload = try await readExactly(length, from: socket)
        return String(decoding: payload, as: UTF8.self)
    }

    static func readExactly(_ count: Int, from socket: any AndroidRunnerSocket) async throws -> Data {
        var data = Data()
        while data.count < count {
            let chunk = try await socket.read(maximumBytes: count - data.count)
            guard !chunk.isEmpty else { throw AndroidAdbDeviceTrackerError.closed }
            data.append(chunk)
        }
        return data
    }
}

enum AndroidAdbDeviceTrackerError: Error, Equatable, CustomStringConvertible {
    case closed
    case refused(String)
    case malformedLength(String)

    var description: String {
        switch self {
        case .closed: "the adb server closed the connection"
        case let .refused(reason): "the adb server refused the request: \(reason)"
        case let .malformedLength(header): "the adb server sent an invalid length \"\(header)\""
        }
    }
}
