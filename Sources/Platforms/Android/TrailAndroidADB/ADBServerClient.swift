import Foundation
import NIOCore
import NIOPosix
import TrailLogging

/// Where the adb server listens. Trail always talks to the user's default server: on macOS the
/// server holds USB devices exclusively, so a private server would steal them from Android Studio.
public struct ADBServerEndpoint: Sendable, Hashable {
    public static let `default` = ADBServerEndpoint(host: "127.0.0.1", port: 5037)

    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }
}

/// Client of the adb server's smart-socket protocol, without spawning `adb`.
///
/// One TCP connection per exchange, as the `adb` client does: `host:transport:<serial>` binds the
/// socket to one device, and `host:track-devices-l` keeps its socket open for updates. The client
/// never starts or kills the server.
public struct ADBServerClient: Sendable {
    public static let defaultTimeoutNanoseconds: UInt64 = 5_000_000_000

    private let endpoint: ADBServerEndpoint
    private let eventLoopGroup: any EventLoopGroup

    public init(
        endpoint: ADBServerEndpoint = .default,
        eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) {
        self.endpoint = endpoint
        self.eventLoopGroup = eventLoopGroup
    }

    /// A `host:` service that answers one length-prefixed payload (`host:version`,
    /// `host:devices-l`, …).
    ///
    /// `redactedAs` is for a service whose name carries a secret (`host:pair:<code>:<address>`):
    /// every error the exchange throws names the service by this label instead, so the secret never
    /// reaches a log line or a diagnostic through `ADBServerError`.
    public func hostQuery(
        _ service: String,
        redactedAs label: String? = nil,
        timeoutNanoseconds: UInt64 = Self.defaultTimeoutNanoseconds
    ) async throws -> Data {
        do {
            return try await withDeadline(timeoutNanoseconds, service: label ?? service) {
                try await exchange { stream in
                    try await stream.request(service)
                    var prefix = try await stream.read(exactly: 4)
                    // `host:pair` answers OKAY, then a second status of its own before the message
                    // (`OKAYFAIL0031Failed: Wrong password…`, measured on adb 37.0.1); success
                    // carries the message straight away. The message is what callers parse.
                    if prefix == Data("FAIL".utf8) || prefix == Data("OKAY".utf8) {
                        prefix = try await stream.read(exactly: 4)
                    }
                    guard let length = ADBWire.decodeLength(prefix) else {
                        throw ADBServerError.protocolViolation(detail: "invalid length prefix")
                    }
                    return try await stream.read(exactly: length)
                }
            }
        } catch let error as ADBServerError {
            guard let label else { throw error }
            throw error.naming(service: service, as: label)
        }
    }

    /// The server's protocol version (`host:version`), as a decimal.
    public func serverVersion() async throws -> Int {
        let payload = try await hostQuery("host:version")
        guard let version = ADBWire.decodeLength(payload) else {
            throw ADBServerError.protocolViolation(detail: "invalid version payload")
        }
        return version
    }

    /// The current device list (`host:devices-l`).
    public func devices() async throws -> [ADBDeviceEntry] {
        ADBDeviceListParser.parse(String(decoding: try await hostQuery("host:devices-l"), as: UTF8.self))
    }

    /// Runs `command` with the legacy `shell:` service on one transport and returns its standard
    /// output and error, merged as the device writes them, until the device closes the stream.
    public func shell(
        serial: String,
        command: String,
        maximumOutputBytes: Int = 1 << 20,
        timeoutNanoseconds: UInt64 = Self.defaultTimeoutNanoseconds
    ) async throws -> Data {
        try await withDeadline(timeoutNanoseconds, service: "shell:\(command)") {
            try await exchange { stream in
                try await stream.request("host:transport:\(serial)")
                try await stream.request("shell:\(command)")
                return try await stream.readToEnd(maximumBytes: maximumOutputBytes)
            }
        }
    }

    /// Each element is the complete device list after a change, starting with the current one.
    /// The stream ends with an error when the server goes away; reconnecting is the caller's
    /// policy.
    public func trackDevices() -> AsyncThrowingStream<[ADBDeviceEntry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await exchange { stream in
                        try await stream.request("host:track-devices-l")
                        var decoder = ADBLengthPrefixedDecoder()
                        while true {
                            let chunk = try await stream.readSome()
                            guard !chunk.isEmpty else {
                                throw ADBServerError.closed(service: "host:track-devices-l")
                            }
                            for payload in try decoder.feed(chunk) {
                                continuation.yield(
                                    ADBDeviceListParser.parse(String(decoding: payload, as: UTF8.self))
                                )
                            }
                        }
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static let logger = TrailLogger(.android, "adb.server")

    private func exchange<Result: Sendable>(
        _ body: (inout ADBStream) async throws -> Result
    ) async throws -> Result {
        let channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>
        do {
            channel = try await ClientBootstrap(group: eventLoopGroup)
                .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
                .connectTimeout(.seconds(2))
                .connect(host: endpoint.host, port: endpoint.port) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                            wrappingChannelSynchronously: channel
                        )
                    }
                }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.debug(
                "adb server connection failed",
                ["host": .private(endpoint.host), "port": .public(endpoint.port), "error": .error(error)])
            throw ADBServerError.serverUnavailable(port: endpoint.port)
        }
        return try await channel.executeThenClose { inbound, outbound in
            var stream = ADBStream(iterator: inbound.makeAsyncIterator(), outbound: outbound)
            return try await body(&stream)
        }
    }
}

/// Exact and bounded reads over one adb server socket.
struct ADBStream {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    private let outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    private var buffer = Data()
    private var lastService = ""

    init(
        iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    ) {
        self.iterator = iterator
        self.outbound = outbound
    }

    /// Sends `service` and consumes the server's `OKAY`; `FAIL` becomes `ADBServerError.failed`.
    mutating func request(_ service: String) async throws {
        lastService = service
        try await outbound.write(ByteBuffer(bytes: try ADBWire.encodeRequest(service)))
        let status = try await read(exactly: 4)
        if status == ADBWire.okay { return }
        guard status == ADBWire.fail else {
            throw ADBServerError.protocolViolation(detail: "unexpected status")
        }
        guard let length = ADBWire.decodeLength(try await read(exactly: 4)) else {
            throw ADBServerError.protocolViolation(detail: "invalid failure length")
        }
        let reason = String(decoding: try await read(exactly: length), as: UTF8.self)
        throw ADBServerError.failed(service: service, reason: reason)
    }

    mutating func read(exactly count: Int) async throws -> Data {
        while buffer.count < count {
            guard let next = try await iterator.next() else {
                throw ADBServerError.closed(service: lastService)
            }
            buffer.append(contentsOf: next.readableBytesView)
        }
        let result = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        return result
    }

    /// Whatever is buffered, or the next chunk; empty at end of stream.
    mutating func readSome() async throws -> Data {
        if !buffer.isEmpty {
            defer { buffer = Data() }
            return buffer
        }
        guard let next = try await iterator.next() else { return Data() }
        return Data(next.readableBytesView)
    }

    mutating func readToEnd(maximumBytes: Int) async throws -> Data {
        // Bytes that arrived with the last status belong to the output too.
        var output = buffer
        buffer = Data()
        while output.count <= maximumBytes, let next = try await iterator.next() {
            output.append(contentsOf: next.readableBytesView)
        }
        guard output.count <= maximumBytes else {
            throw ADBServerError.outputLimitExceeded(limit: maximumBytes)
        }
        return output
    }
}

private func withDeadline<Result: Sendable>(
    _ nanoseconds: UInt64,
    service: String,
    _ body: @escaping @Sendable () async throws -> Result
) async throws -> Result {
    try await withThrowingTaskGroup(of: Result.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            throw ADBServerError.timedOut(service: service)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else {
            throw ADBServerError.timedOut(service: service)
        }
        return first
    }
}
