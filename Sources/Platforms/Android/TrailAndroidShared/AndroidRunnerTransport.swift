import Foundation
import NIOCore
import NIOPosix
import Synchronization
import TrailRuntime

package enum AndroidRunnerTransportError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidConfiguration(field: String)
    case forwardFailed
    case invalidForwardPort
    case connectionFailed
    case connectionClosed
    case inboundBufferExceeded
    case malformedSocketRead
    case teardownUnproven

    package var description: String {
        switch self {
        case let .invalidConfiguration(field):
            "The Android Runner transport configuration is invalid: \(field)."
        case .forwardFailed:
            "The ADB forward for the Android Runner could not be established."
        case .invalidForwardPort:
            "ADB returned an invalid local port for the Android Runner forward."
        case .connectionFailed:
            "The Android Runner TCP connection could not be established."
        case .connectionClosed:
            "The Android Runner TCP connection closed unexpectedly."
        case .inboundBufferExceeded:
            "The Android Runner TCP connection exceeded its bounded inbound buffer."
        case .malformedSocketRead:
            "The Android Runner socket returned an invalid read."
        case .teardownUnproven:
            "The Android Runner transport teardown could not prove resource absence."
        }
    }

    package var trailError: TrailError {
        switch self {
        case .invalidConfiguration, .invalidForwardPort, .malformedSocketRead:
            TrailError(code: .invalidArgument, message: description)
        case .forwardFailed:
            TrailError(
                code: .hostTransportUnavailable,
                message: description,
                retryable: true,
            )
        case .connectionFailed, .connectionClosed, .inboundBufferExceeded:
            TrailError(code: .runnerUnavailable, message: description, retryable: true)
        case .teardownUnproven:
            TrailError(code: .internal, message: description)
        }
    }
}

protocol AndroidRunnerSocket: Sendable {
    /// Returns at most `maximumBytes`. Returning an empty value means EOF.
    func read(maximumBytes: Int) async throws -> Data
    func write(_ data: Data) async throws
    func close() async throws
}

protocol AndroidRunnerSocketConnecting: Sendable {
    func connect(host: String, port: Int) async throws -> any AndroidRunnerSocket
}

struct NIOAndroidRunnerSocketConnector: AndroidRunnerSocketConnecting {
    private let eventLoopGroup: any EventLoopGroup

    init(eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.eventLoopGroup = eventLoopGroup
    }

    func connect(host: String, port: Int) async throws -> any AndroidRunnerSocket {
        guard !host.isEmpty else {
            throw AndroidRunnerTransportError.invalidConfiguration(field: "host")
        }
        guard (1 ... Int(UInt16.max)).contains(port) else {
            throw AndroidRunnerTransportError.invalidConfiguration(field: "port")
        }

        do {
            let inbox = AndroidRunnerSocketInbox(
                maximumBufferedBytes: AndroidRunnerPrivateProtocol.maximumInboundFrameSize,
            )
            let channel = try await ClientBootstrap(group: eventLoopGroup)
                .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
                .channelOption(ChannelOptions.autoRead, value: false)
                .channelInitializer { channel in
                    channel.pipeline.addHandler(
                        AndroidRunnerNIOInboundHandler(
                            inbox: inbox,
                            maximumInboundChunkBytes: AndroidRunnerPrivateProtocol
                                .maximumInboundFrameSize,
                        ),
                    )
                }
                .connect(host: host, port: port)
                .get()
            return NIOAndroidRunnerSocket(channel: channel, inbox: inbox)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AndroidLog.runner.debug("android_runner_connect_failed host=\(host, privacy: .private) port=\(port, privacy: .public) error=\(error: error)")
            throw AndroidRunnerTransportError.connectionFailed
        }
    }
}

private struct AndroidRunnerSocketWaiter: Sendable {
    let id: UInt64
    let maximumBytes: Int
    let continuation: CheckedContinuation<Data, any Error>
}

/// Bounded bridge between NIO's inbound sequence and request-driven exact reads.
private actor AndroidRunnerSocketInbox {
    private let maximumBufferedBytes: Int
    private var buffered = Data()
    private var waiter: AndroidRunnerSocketWaiter?
    private var nextWaiterID: UInt64 = 0
    private var cancelledBeforeInstall: Set<UInt64> = []
    private var terminalError: (any Error)?
    private var finished = false

    init(maximumBufferedBytes: Int) {
        self.maximumBufferedBytes = maximumBufferedBytes
    }

    @discardableResult
    func push(_ data: Data) -> Bool {
        guard !finished else { return false }
        guard !data.isEmpty else { return true }

        if let waiter {
            self.waiter = nil
            let deliveredCount = min(waiter.maximumBytes, data.count)
            let delivered = Data(data.prefix(deliveredCount))
            let remainder = data.dropFirst(deliveredCount)
            if remainder.count > maximumBufferedBytes {
                finish(throwing: AndroidRunnerTransportError.inboundBufferExceeded)
                waiter.continuation.resume(
                    throwing: AndroidRunnerTransportError.inboundBufferExceeded,
                )
                return false
            }
            buffered.append(contentsOf: remainder)
            waiter.continuation.resume(returning: delivered)
            return true
        }

        guard buffered.count <= maximumBufferedBytes - min(data.count, maximumBufferedBytes + 1)
        else {
            finish(throwing: AndroidRunnerTransportError.inboundBufferExceeded)
            return false
        }
        buffered.append(data)
        return true
    }

    func read(maximumBytes: Int) async throws -> Data {
        guard maximumBytes > 0 else {
            throw AndroidRunnerTransportError.invalidConfiguration(field: "maximumBytes")
        }
        if !buffered.isEmpty {
            let count = min(maximumBytes, buffered.count)
            let result = Data(buffered.prefix(count))
            buffered.removeFirst(count)
            return result
        }
        if let terminalError { throw terminalError }
        if finished { return Data() }
        guard waiter == nil else {
            throw TrailError(
                code: .internal,
                message: "The Android Runner socket supports one in-flight read.",
            )
        }

        nextWaiterID &+= 1
        let id = nextWaiterID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                installWaiter(
                    AndroidRunnerSocketWaiter(
                        id: id,
                        maximumBytes: maximumBytes,
                        continuation: continuation,
                    ),
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        guard !finished else { return }
        finished = true
        terminalError = error
        if let waiter {
            self.waiter = nil
            if let error {
                waiter.continuation.resume(throwing: error)
            } else {
                waiter.continuation.resume(returning: Data())
            }
        }
    }

    private func installWaiter(_ candidate: AndroidRunnerSocketWaiter) {
        if cancelledBeforeInstall.remove(candidate.id) != nil || Task.isCancelled {
            candidate.continuation.resume(throwing: CancellationError())
            return
        }
        if let terminalError {
            candidate.continuation.resume(throwing: terminalError)
            return
        }
        if finished {
            candidate.continuation.resume(returning: Data())
            return
        }
        waiter = candidate
    }

    private func cancelWaiter(id: UInt64) {
        guard let waiter else {
            cancelledBeforeInstall.insert(id)
            return
        }
        guard waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume(throwing: CancellationError())
    }
}

/// Bridges raw NIO reads into the bounded inbox while `autoRead=false` keeps socket pressure
/// coupled to completed delivery. Handler state is accessed only on its channel event loop.
private final class AndroidRunnerNIOInboundHandler: ChannelInboundHandler,
    @unchecked Sendable
{
    typealias InboundIn = ByteBuffer

    private let inbox: AndroidRunnerSocketInbox
    private let maximumInboundChunkBytes: Int
    private var deliveryTask: Task<Bool, Never>?

    init(
        inbox: AndroidRunnerSocketInbox,
        maximumInboundChunkBytes: Int,
    ) {
        self.inbox = inbox
        self.maximumInboundChunkBytes = maximumInboundChunkBytes
    }

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        context.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let readableBytes = buffer.readableBytes
        // Reject an over-ceiling NIO chunk before materializing it as Foundation `Data`. The
        // inbox separately enforces the aggregate ceiling across fragmented socket reads.
        guard readableBytes > 0,
              readableBytes <= maximumInboundChunkBytes,
              let bytes = buffer.readBytes(length: readableBytes)
        else {
            finish(
                context: context,
                error: AndroidRunnerTransportError.malformedSocketRead,
            )
            return
        }

        let previous = deliveryTask
        let inbox = inbox
        deliveryTask = Task {
            if let previous {
                let accepted = await previous.value
                guard accepted else { return false }
            }
            return await inbox.push(Data(bytes))
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        let deliveryTask = deliveryTask
        let channel = context.channel
        Task {
            if let deliveryTask {
                let accepted = await deliveryTask.value
                guard accepted else {
                    channel.close(promise: nil)
                    return
                }
            }
            channel.read()
        }
        context.fireChannelReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(context: context, error: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: any Error) {
        finish(
            context: context,
            error: AndroidRunnerTransportError.connectionClosed,
        )
        context.close(promise: nil)
    }

    private func finish(context _: ChannelHandlerContext, error: (any Error)?) {
        let previous = deliveryTask
        let inbox = inbox
        deliveryTask = Task {
            if let previous {
                _ = await previous.value
            }
            await inbox.finish(throwing: error)
            return false
        }
    }
}

private actor NIOAndroidRunnerSocketCloseState {
    private var task: Task<Void, any Error>?

    func close(
        channel: any Channel,
        inbox: AndroidRunnerSocketInbox,
    ) async throws {
        if let task {
            return try await task.value
        }

        let task = Task<Void, any Error> {
            if channel.isActive {
                do {
                    try await channel.close().get()
                } catch ChannelError.alreadyClosed {
                    // The authenticated Runner closes its side after acknowledging graceful
                    // shutdown. A remote close racing this host close already proves the TCP
                    // channel is absent; it is not a teardown failure.
                }
            }
            try await channel.closeFuture.get()
            await inbox.finish()
        }
        self.task = task
        try await task.value
    }
}

private struct NIOAndroidRunnerSocket: AndroidRunnerSocket {
    private let channel: any Channel
    private let inbox: AndroidRunnerSocketInbox
    private let closeState = NIOAndroidRunnerSocketCloseState()

    init(channel: any Channel, inbox: AndroidRunnerSocketInbox) {
        self.channel = channel
        self.inbox = inbox
    }

    func read(maximumBytes: Int) async throws -> Data {
        try await inbox.read(maximumBytes: maximumBytes)
    }

    func write(_ data: Data) async throws {
        do {
            try await channel.writeAndFlush(ByteBuffer(bytes: data)).get()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AndroidRunnerTransportError.connectionClosed
        }
    }

    func close() async throws {
        try await closeState.close(
            channel: channel,
            inbox: inbox,
        )
    }
}

struct AndroidRunnerForwardLease: Sendable, Hashable {
    let serial: String
    let localPort: Int
    let guestPort: Int
}

protocol AndroidRunnerForwardControlling: Sendable {
    func open(serial: String, guestPort: Int, timeoutNanoseconds: UInt64) async throws
        -> AndroidRunnerForwardLease
    func close(_ lease: AndroidRunnerForwardLease, timeoutNanoseconds: UInt64) async
        -> SessionTeardownReport
}

struct AndroidRunnerADBForwardController: AndroidRunnerForwardControlling {
    private let adbPath: String
    private let executor: any AndroidCommandExecuting

    init(adbPath: String, executor: any AndroidCommandExecuting) {
        self.adbPath = adbPath
        self.executor = executor
    }

    func open(
        serial: String,
        guestPort: Int,
        timeoutNanoseconds: UInt64,
    ) async throws -> AndroidRunnerForwardLease {
        guard !serial.isEmpty else {
            throw AndroidRunnerTransportError.invalidConfiguration(field: "serial")
        }
        guard (1 ... Int(UInt16.max)).contains(guestPort) else {
            throw AndroidRunnerTransportError.invalidConfiguration(field: "guestPort")
        }

        let result: AndroidCommandResult
        do {
            result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: [
                        "-s", serial,
                        "forward", "tcp:0", "tcp:\(guestPort)",
                    ],
                    outputLimitBytes: 64 * 1024,
                ),
                timeoutNanoseconds: timeoutNanoseconds,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AndroidRunnerTransportError.forwardFailed
        }
        guard result.termination.succeeded else {
            throw AndroidRunnerTransportError.forwardFailed
        }
        let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let localPort = Int(value), (1 ... Int(UInt16.max)).contains(localPort) else {
            throw AndroidRunnerTransportError.invalidForwardPort
        }
        return AndroidRunnerForwardLease(
            serial: serial,
            localPort: localPort,
            guestPort: guestPort,
        )
    }

    func close(
        _ lease: AndroidRunnerForwardLease,
        timeoutNanoseconds: UInt64,
    ) async -> SessionTeardownReport {
        // A removal that fails (adb answers "not found" for a forward it already dropped with a
        // vanished transport) is judged by the listing below: only a forward still listed is a leak.
        var failures: [CleanupFailure] = []
        do {
            let removal = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: [
                        "-s", lease.serial,
                        "forward", "--remove", "tcp:\(lease.localPort)",
                    ],
                    outputLimitBytes: 64 * 1024,
                ),
                timeoutNanoseconds: timeoutNanoseconds,
            )
            if !removal.termination.succeeded {
                failures.append(Self.cleanupFailure(
                    message: "ADB did not confirm removal of the Android Runner forward.",
                ))
            }
        } catch {
            failures.append(Self.cleanupFailure(
                message: error is CancellationError
                    ? "Removal of the Android Runner forward was cancelled."
                    : "Removal of the Android Runner forward failed.",
            ))
        }

        do {
            let listing = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["forward", "--list"],
                    outputLimitBytes: 256 * 1024,
                ),
                timeoutNanoseconds: timeoutNanoseconds,
            )
            guard listing.termination.succeeded else {
                failures.append(Self.cleanupFailure(
                    message: "ADB could not verify removal of the Android Runner forward.",
                ))
                return SessionTeardownReport(
                    resourceAbsenceProven: false,
                    failures: failures,
                )
            }
            let isPresent = Self.contains(lease, in: listing.standardOutput)
            if isPresent {
                failures.append(Self.cleanupFailure(
                    message: "The Android Runner forward remained after teardown.",
                ))
            } else if !failures.isEmpty {
                // Absent after all: the failed removal found nothing to remove.
                failures.removeAll()
            }
            return SessionTeardownReport(
                resourceAbsenceProven: !isPresent,
                failures: failures,
            )
        } catch {
            failures.append(Self.cleanupFailure(
                message: error is CancellationError
                    ? "Verification of Android Runner forward removal was cancelled."
                    : "Verification of Android Runner forward removal failed.",
            ))
            return SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: failures,
            )
        }
    }

    private static func contains(
        _ lease: AndroidRunnerForwardLease,
        in listing: String,
    ) -> Bool {
        listing.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 3 else { return false }
            // Any transport holding the local port counts: adb drops a vanished transport's
            // forwards, so absence must not depend on the serial the lease was opened with.
            return fields[1] == "tcp:\(lease.localPort)"
        }
    }

    private static func cleanupFailure(message: String) -> CleanupFailure {
        CleanupFailure(
            resource: "android-runner-adb-forward",
            code: .hostTransportUnavailable,
            message: message,
        )
    }
}

/// One private-protocol channel to a Runner generation.
///
/// A single reader task owns the socket's inbound side from the first receive on: it splits the
/// Runner's unsolicited `runner.ui.changed` push from responses, which wait in
/// order for `receiveBody`. So a push that lands between two exchanges is seen at once, and a
/// receive the caller abandoned never leaves half a frame in the socket.
actor AndroidRunnerTransport {
    private let socket: any AndroidRunnerSocket
    private let forwardController: any AndroidRunnerForwardControlling
    private let forwardLease: AndroidRunnerForwardLease
    private let teardownTimeoutNanoseconds: UInt64
    private var closeTask: Task<SessionTeardownReport, Never>?
    private let responses = AndroidRunnerInboundFrames()
    /// One signal per Runner push kind; each ends with the channel.
    private let pushSignals = AndroidRunnerPushSignals()
    private var reader: Task<Void, Never>?

    static func open(
        serial: String,
        guestPort: Int,
        forwardController: any AndroidRunnerForwardControlling,
        socketConnector: any AndroidRunnerSocketConnecting = NIOAndroidRunnerSocketConnector(),
        timeoutNanoseconds: UInt64,
    ) async throws -> AndroidRunnerTransport {
        guard timeoutNanoseconds > 0 else {
            throw AndroidRunnerTransportError.invalidConfiguration(
                field: "timeoutNanoseconds",
            )
        }

        let lease = try await forwardController.open(
            serial: serial,
            guestPort: guestPort,
            timeoutNanoseconds: timeoutNanoseconds,
        )
        do {
            let socket = try await withAndroidRunnerTimeout(
                nanoseconds: timeoutNanoseconds,
                operation: "android-runner-connect",
            ) {
                try await socketConnector.connect(host: "127.0.0.1", port: lease.localPort)
            }
            return AndroidRunnerTransport(
                socket: socket,
                forwardController: forwardController,
                forwardLease: lease,
                teardownTimeoutNanoseconds: timeoutNanoseconds,
            )
        } catch {
            let report = await forwardController.close(
                lease,
                timeoutNanoseconds: timeoutNanoseconds,
            )
            let underlying: TrailError = if let trailError = error as? TrailError {
                trailError
            } else if let transportError = error as? AndroidRunnerTransportError {
                transportError.trailError
            } else if error is CancellationError {
                TrailError(
                    code: .cancelled,
                    message: "The Android Runner connection was cancelled.",
                )
            } else {
                AndroidRunnerTransportError.connectionFailed.trailError
            }
            throw SessionSetupFailure(
                error: underlying,
                resourceAbsenceProven: report.resourceAbsenceProven,
            )
        }
    }

    /// Test-only/intra-module seam. Production opens through ADB and a loopback connector.
    init(
        socket: any AndroidRunnerSocket,
        forwardController: any AndroidRunnerForwardControlling,
        forwardLease: AndroidRunnerForwardLease,
        teardownTimeoutNanoseconds: UInt64,
    ) {
        self.socket = socket
        self.forwardController = forwardController
        self.forwardLease = forwardLease
        self.teardownTimeoutNanoseconds = teardownTimeoutNanoseconds
    }

    func sendBody(
        _ body: Data,
        maximumBodySize: Int = AndroidRunnerPrivateProtocol.maximumControlFrameSize,
    ) async throws {
        try requireOpen()
        let frame = try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: maximumBodySize,
        )
        do {
            try await socket.write(frame)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AndroidRunnerTransportError.connectionClosed
        }
    }

    /// Reads one bounded private-protocol response. Production callers use the default for
    /// control and an explicit large-domain bound for Perception or Runner-hosted Tools payloads.
    func receiveBody(
        maximumBodySize: Int = AndroidRunnerPrivateProtocol.maximumControlFrameSize,
    ) async throws -> Data {
        try requireOpen()
        startReader()
        let body = try await responses.next()
        try AndroidRunnerPrivateProtocol.requireBodySize(body.count, maximumBodySize: maximumBodySize)
        return body
    }

    /// A signal each time the Runner sends `push`; it ends with the channel. The Runner pushes
    /// only after the push's subscribe (`AndroidRunnerConnection.pushes`).
    func pushes(_ push: AndroidRunnerPush) -> AsyncStream<Void> {
        startReader()
        return pushSignals[push].changes()
    }

    private func startReader() {
        guard reader == nil else { return }
        let socket = socket
        let responses = responses
        let pushSignals = pushSignals
        reader = Task {
            do {
                while true {
                    let header = try await Self.receiveExactly(MemoryLayout<UInt32>.size, from: socket)
                    let length = try AndroidRunnerPrivateProtocol.decodeFrameLength(
                        header,
                        // The largest body any response may have (Perception and Tools share it).
                        maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
                    )
                    let body = try await Self.receiveExactly(length, from: socket)
                    if let push = AndroidRunnerPrivateProtocol.push(in: body) {
                        pushSignals[push].notify()
                    } else {
                        responses.deliver(body)
                    }
                }
            } catch is CancellationError {
                responses.finish(AndroidRunnerTransportError.connectionClosed)
            } catch {
                responses.finish(error)
            }
            pushSignals.finish()
        }
    }

    func close() async -> SessionTeardownReport {
        if let closeTask {
            return await closeTask.value
        }

        let socket = socket
        let forwardController = forwardController
        let forwardLease = forwardLease
        let timeout = teardownTimeoutNanoseconds
        reader?.cancel()
        responses.finish(AndroidRunnerTransportError.connectionClosed)
        pushSignals.finish()
        let task = Task<SessionTeardownReport, Never> {
            await Self.closeResources(
                socket: socket,
                forwardController: forwardController,
                forwardLease: forwardLease,
                timeoutNanoseconds: timeout,
            )
        }
        closeTask = task
        return await task.value
    }

    /// Re-probes teardown after an earlier uncertain result; it never reopens the channel.
    func recoverAbsence() async -> SessionTeardownReport {
        await Self.closeResources(
            socket: socket,
            forwardController: forwardController,
            forwardLease: forwardLease,
            timeoutNanoseconds: teardownTimeoutNanoseconds,
        )
    }

    private static func closeResources(
        socket: any AndroidRunnerSocket,
        forwardController: any AndroidRunnerForwardControlling,
        forwardLease: AndroidRunnerForwardLease,
        timeoutNanoseconds: UInt64,
    ) async -> SessionTeardownReport {
        var failures: [CleanupFailure] = []
        var socketAbsenceProven = false
        do {
            try await socket.close()
            socketAbsenceProven = true
        } catch {
            failures.append(
                CleanupFailure(
                    resource: "android-runner-tcp-connection",
                    code: .runnerUnavailable,
                    message: "The Android Runner TCP connection could not be closed.",
                ),
            )
        }

        let forwardReport = await forwardController.close(
            forwardLease,
            timeoutNanoseconds: timeoutNanoseconds,
        )
        return SessionTeardownReport(
            resourceAbsenceProven: socketAbsenceProven
                && forwardReport.resourceAbsenceProven,
            failures: failures + forwardReport.failures,
        )
    }

    private static func receiveExactly(_ count: Int, from socket: any AndroidRunnerSocket) async throws -> Data {
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            try Task.checkCancellation()
            let chunk: Data
            do {
                chunk = try await socket.read(maximumBytes: count - result.count)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AndroidRunnerTransportError.connectionClosed
            }
            guard !chunk.isEmpty else {
                throw AndroidRunnerTransportError.connectionClosed
            }
            guard chunk.count <= count - result.count else {
                throw AndroidRunnerTransportError.malformedSocketRead
            }
            result.append(chunk)
        }
        return result
    }

    private func requireOpen() throws {
        guard closeTask == nil else {
            throw AndroidRunnerTransportError.connectionClosed
        }
    }
}

/// The monotonic instant `nanoseconds` from now on `clock`, saturating instead of overflowing.
package func androidRunnerDeadline(after nanoseconds: UInt64, on clock: any RuntimeClock) -> UInt64 {
    monotonicDeadline(after: .nanoseconds(Int64(clamping: nanoseconds)), from: clock.now())
}

package func withAndroidRunnerTimeout<Value: Sendable>(
    nanoseconds: UInt64,
    operation: String,
    clock: any RuntimeClock = ContinuousRuntimeClock(),
    body: @escaping @Sendable () async throws -> Value,
) async throws -> Value {
    let deadline = androidRunnerDeadline(after: nanoseconds, on: clock)
    return try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await clock.sleep(untilMonotonicNanoseconds: deadline)
            throw TrailError(
                code: .timeout,
                message: "The Android Runner operation exceeded its deadline.",
                retryable: true,
                details: [.init(key: "operation", value: operation)],
            )
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else {
            throw CancellationError()
        }
        return result
    }
}

/// Responses the reader task took off the socket, waiting in order for `receiveBody`.
final class AndroidRunnerInboundFrames: Sendable {
    private struct State {
        var frames: [Data] = []
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Data, any Error>)] = []
        var nextWaiterID: UInt64 = 0
        var terminal: (any Error)?
    }

    private let state = Mutex(State())

    func deliver(_ frame: Data) {
        let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
            guard state.terminal == nil else { return nil }
            if !state.waiters.isEmpty { return state.waiters.removeFirst().continuation }
            state.frames.append(frame)
            return nil
        }
        waiter?.resume(returning: frame)
    }

    /// No frame comes after this; queued frames are still read first.
    func finish(_ error: any Error) {
        let waiters = state.withLock { state -> [CheckedContinuation<Data, any Error>] in
            guard state.terminal == nil else { return [] }
            state.terminal = error
            defer { state.waiters = [] }
            return state.waiters.map(\.continuation)
        }
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    /// The next response; a cancelled caller leaves the frame for the next one.
    func next() async throws -> Data {
        let id = state.withLock { state -> UInt64 in
            state.nextWaiterID &+= 1
            return state.nextWaiterID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                enum Outcome { case frame(Data), failure(any Error), wait }
                let outcome = state.withLock { state -> Outcome in
                    if !state.frames.isEmpty { return .frame(state.frames.removeFirst()) }
                    if let terminal = state.terminal { return .failure(terminal) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    state.waiters.append((id, continuation))
                    return .wait
                }
                switch outcome {
                case let .frame(frame): continuation.resume(returning: frame)
                case let .failure(error): continuation.resume(throwing: error)
                case .wait: break
                }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

/// One `AndroidRunnerUIChangeSignal` per push kind, all made up front (the set is fixed).
final class AndroidRunnerPushSignals: Sendable {
    private let signals: [AndroidRunnerPush: AndroidRunnerUIChangeSignal] = Dictionary(
        uniqueKeysWithValues: AndroidRunnerPush.allCases.map { ($0, AndroidRunnerUIChangeSignal()) }
    )

    subscript(push: AndroidRunnerPush) -> AndroidRunnerUIChangeSignal {
        // Every case is in the dictionary (built from `allCases`).
        signals[push]!
    }

    func finish() {
        for signal in signals.values { signal.finish() }
    }
}

/// Fans the Runner's `runner.ui.changed` out to every listener, latest-only per listener.
final class AndroidRunnerUIChangeSignal: Sendable {
    private struct State {
        var nextID: UInt64 = 0
        var listeners: [UInt64: AsyncStream<Void>.Continuation] = [:]
        var finished = false
    }

    private let state = Mutex(State())

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> UInt64? in
            guard !state.finished else { return nil }
            state.nextID &+= 1
            state.listeners[state.nextID] = continuation
            return state.nextID
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    func notify() {
        let listeners = state.withLock { Array($0.listeners.values) }
        for listener in listeners { listener.yield() }
    }

    func finish() {
        let listeners = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            state.finished = true
            defer { state.listeners = [:] }
            return Array(state.listeners.values)
        }
        for listener in listeners { listener.finish() }
    }
}
