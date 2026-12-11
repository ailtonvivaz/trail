import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android Runner transport")
struct AndroidRunnerTransportTests {
    @Test("ADB forward uses structured argv and parses the allocated loopback port")
    func opensForward() async throws {
        let executor = RecordingAndroidCommandExecutor(results: [
            AndroidCommandResult(
                termination: .exited(0),
                standardOutput: "43127\n",
                standardError: "",
            ),
        ])
        let controller = AndroidRunnerADBForwardController(
            adbPath: "/sdk/platform-tools/adb",
            executor: executor,
        )

        let lease = try await controller.open(
            serial: "emulator-5554",
            guestPort: 38181,
            timeoutNanoseconds: 1_000_000_000,
        )

        #expect(lease.localPort == 43127)
        #expect(lease.guestPort == 38181)
        let command = try #require(await executor.commands.first)
        #expect(command.executable == "/sdk/platform-tools/adb")
        #expect(
            command.arguments == [
                "-s", "emulator-5554", "forward", "tcp:0", "tcp:38181",
            ],
        )
    }

    @Test("A removal that finds nothing to remove is clean once the listing proves the forward absent")
    func teardownVerifiesAbsence() async {
        let executor = RecordingAndroidCommandExecutor(results: [
            AndroidCommandResult(
                termination: .exited(1),
                standardOutput: "",
                standardError: "listener not found",
            ),
            AndroidCommandResult(
                termination: .exited(0),
                standardOutput: "other-serial tcp:44001 tcp:38181\n",
                standardError: "",
            ),
        ])
        let controller = AndroidRunnerADBForwardController(
            adbPath: "adb",
            executor: executor,
        )

        let report = await controller.close(
            AndroidRunnerForwardLease(
                serial: "emulator-5554",
                localPort: 43127,
                guestPort: 38181,
            ),
            timeoutNanoseconds: 1_000_000_000,
        )

        // adb dropped the forward with its transport: nothing leaked, so device stop is not refused.
        #expect(report.resourceAbsenceProven)
        #expect(report.failures.isEmpty)
        #expect(await executor.commands.count == 2)
    }

    @Test("Forward teardown is proven when the lease's transport vanished and the port is unlisted")
    func teardownProvenAfterTransportVanished() async {
        let report = await closeForward(removal: .exited(1), listing: .exited(0), listingOutput: "")
        #expect(report.resourceAbsenceProven)
    }

    @Test("Forward teardown is not proven while any transport still lists the local port")
    func teardownNotProvenWhilePortListed() async {
        let report = await closeForward(
            removal: .exited(1), listing: .exited(0),
            listingOutput: "adb-OTHER._adb-tls-connect._tcp tcp:43127 tcp:38181\n"
        )
        #expect(!report.resourceAbsenceProven)
        #expect(!report.failures.isEmpty)
    }

    @Test("Forward teardown is not proven when the listing itself fails")
    func teardownNotProvenWhenListingFails() async {
        let report = await closeForward(removal: .exited(1), listing: .exited(1), listingOutput: "")
        #expect(!report.resourceAbsenceProven)
    }

    private func closeForward(
        removal: AndroidCommandTermination, listing: AndroidCommandTermination, listingOutput: String
    ) async -> SessionTeardownReport {
        let executor = RecordingAndroidCommandExecutor(results: [
            AndroidCommandResult(termination: removal, standardOutput: "", standardError: "no such transport"),
            AndroidCommandResult(termination: listing, standardOutput: listingOutput, standardError: ""),
        ])
        let controller = AndroidRunnerADBForwardController(adbPath: "adb", executor: executor)
        return await controller.close(
            AndroidRunnerForwardLease(serial: "TESTSERIAL01", localPort: 43127, guestPort: 38181),
            timeoutNanoseconds: 1_000_000_000
        )
    }

    @Test("Framing tolerates fragmented reads and writes one bounded frame")
    func fragmentedFrame() async throws {
        let expected = Data("response".utf8)
        let framed = try AndroidRunnerPrivateProtocol.frame(body: expected)
        let socket = ScriptedAndroidRunnerSocket(
            initialInbound: [
                Data(framed.prefix(1)),
                Data(framed.dropFirst(1).prefix(2)),
                Data(framed.dropFirst(3)),
            ],
        )
        let forward = RecordingForwardController()
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: forward,
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )

        #expect(try await transport.receiveBody() == expected)
        let outbound = Data("request".utf8)
        try await transport.sendBody(outbound)
        #expect(try await socket.writes == [AndroidRunnerPrivateProtocol.frame(body: outbound)])
    }

    @Test("The Runner's ui.changed push is a signal, never a response, wherever it lands")
    func separatesUIChangedPush() async throws {
        let push = Data(#"{"version":{"major":0,"minor":1},"type":"runner.ui.changed","payload":{"runnerInstanceID":"runner-1"}}"#.utf8)
        let response = Data(#"{"version":{"major":0,"minor":1},"type":"runner.pong","requestID":"r1","payload":{"runnerInstanceID":"runner-1"}}"#.utf8)
        let socket = ScriptedAndroidRunnerSocket(
            initialInbound: [
                try AndroidRunnerPrivateProtocol.frame(body: push),
                try AndroidRunnerPrivateProtocol.frame(body: response),
                try AndroidRunnerPrivateProtocol.frame(body: push),
            ],
        )
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )
        var changes = await transport.pushes(.uiChanged).makeAsyncIterator()

        #expect(try await transport.receiveBody() == response)
        #expect(await changes.next() != nil)
        _ = await transport.close()
        // The stream ends with the channel.
        while await changes.next() != nil {}
    }

    @Test("The Runner's regional.changed push is its own signal, never a response")
    func separatesRegionalChangedPush() async throws {
        let push = Data(#"{"version":{"major":0,"minor":1},"type":"runner.regional.changed","payload":{"runnerInstanceID":"runner-1"}}"#.utf8)
        let withRequest = Data(#"{"type":"runner.regional.changed","requestID":"r1","payload":{}}"#.utf8)
        #expect(AndroidRunnerPrivateProtocol.push(in: push) == .regionalChanged)
        #expect(AndroidRunnerPrivateProtocol.push(in: withRequest) == nil)

        let socket = ScriptedAndroidRunnerSocket(
            initialInbound: [try AndroidRunnerPrivateProtocol.frame(body: push)],
        )
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )
        var changes = await transport.pushes(.regionalChanged).makeAsyncIterator()
        #expect(await changes.next() != nil)
        _ = await transport.close()
        while await changes.next() != nil {}
    }

    @Test("The Runner's settings.changed push is its own signal, never a response")
    func separatesSettingsChangedPush() async throws {
        let push = Data(#"{"version":{"major":0,"minor":1},"type":"runner.settings.changed","payload":{"runnerInstanceID":"runner-1"}}"#.utf8)
        let withRequest = Data(#"{"type":"runner.settings.changed","requestID":"r1","payload":{}}"#.utf8)
        #expect(AndroidRunnerPrivateProtocol.push(in: push) == .settingsChanged)
        #expect(AndroidRunnerPrivateProtocol.push(in: withRequest) == nil)
        #expect(AndroidRunnerPush.settingsChanged.subscription.request == "runner.settings.subscribe")
        #expect(AndroidRunnerPush.settingsChanged.subscription.answer == "runner.settings.subscribed")

        let socket = ScriptedAndroidRunnerSocket(
            initialInbound: [try AndroidRunnerPrivateProtocol.frame(body: push)],
        )
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )
        var changes = await transport.pushes(.settingsChanged).makeAsyncIterator()
        #expect(await changes.next() != nil)
        _ = await transport.close()
        while await changes.next() != nil {}
    }

    @Test("Each push has its own wire names and signal, apart from the others")
    func separatesRunner122Pushes() async throws {
        let cases: [(AndroidRunnerPush, String)] = [
            (.hingeChanged, "hinge"),
            (.locationChanged, "location"),
            (.screenReaderChanged, "screen-reader"),
        ]
        for (push, name) in cases {
            #expect(push.subscription.request == "runner.\(name).subscribe")
            #expect(push.subscription.answer == "runner.\(name).subscribed")
            let body = Data(#"{"version":{"major":0,"minor":1},"type":"runner.\#(name).changed","payload":{"runnerInstanceID":"runner-1"}}"#.utf8)
            #expect(AndroidRunnerPrivateProtocol.push(in: body) == push)
        }

        let hinge = Data(#"{"version":{"major":0,"minor":1},"type":"runner.hinge.changed","payload":{"runnerInstanceID":"runner-1"}}"#.utf8)
        let socket = ScriptedAndroidRunnerSocket(
            initialInbound: [try AndroidRunnerPrivateProtocol.frame(body: hinge)],
        )
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )
        var location = await transport.pushes(.locationChanged).makeAsyncIterator()
        var hingeChanges = await transport.pushes(.hingeChanged).makeAsyncIterator()
        #expect(await hingeChanges.next() != nil)
        _ = await transport.close()
        // The location signal saw nothing and ends with the channel.
        #expect(await location.next() == nil)
        while await hingeChanges.next() != nil {}
    }

    @Test("A response is never mistaken for the push")
    func pushProbe() {
        let push = Data(#"{"type":"runner.ui.changed","payload":{}}"#.utf8)
        let withRequest = Data(#"{"type":"runner.ui.changed","requestID":"r1","payload":{}}"#.utf8)
        let pong = Data(#"{"type":"runner.pong","requestID":"r1","payload":{}}"#.utf8)
        #expect(AndroidRunnerPrivateProtocol.isUIChangedPush(push))
        #expect(!AndroidRunnerPrivateProtocol.isUIChangedPush(withRequest))
        #expect(!AndroidRunnerPrivateProtocol.isUIChangedPush(pong))
        #expect(!AndroidRunnerPrivateProtocol.isUIChangedPush(Data("not json".utf8)))
    }

    @Test("Only an explicit Tools send may cross the one MiB control limit")
    func sendsBoundedToolFrame() async throws {
        let body = Data(
            repeating: 0x41,
            count: AndroidRunnerPrivateProtocol.maximumControlFrameSize + 1,
        )
        let socket = ScriptedAndroidRunnerSocket()
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )

        await #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            try await transport.sendBody(body)
        }
        #expect(await socket.writes.isEmpty)

        try await transport.sendBody(
            body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
        #expect(
            try await socket.writes == [
                AndroidRunnerPrivateProtocol.frame(
                    body: body,
                    maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
                ),
            ],
        )
    }

    @Test("Only an explicit perception receive may cross the one MiB control limit")
    func receivesBoundedPerceptionFrame() async throws {
        let body = Data(
            repeating: 0x5A,
            count: AndroidRunnerPrivateProtocol.maximumControlFrameSize + 1,
        )
        let framed = try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
        )
        let socket = ScriptedAndroidRunnerSocket(initialInbound: [framed])
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )

        do {
            _ = try await transport.receiveBody()
            Issue.record("Expected the default control receive to reject a perception-sized body")
        } catch let error as AndroidRunnerPrivateProtocolError {
            #expect(error == .frameTooLarge)
        }

        // The failed control receive consumed only the prefix, so an actual response path must
        // choose its limit before reading a frame. Use a fresh transport to prove the permitted
        // perception path independently.
        let perceptionSocket = ScriptedAndroidRunnerSocket(initialInbound: [framed])
        let perceptionTransport = AndroidRunnerTransport(
            socket: perceptionSocket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )
        #expect(
            try await perceptionTransport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
            ) == body,
        )
    }

    @Test("Rejects an over-eight-MiB prefix before reserving a response body")
    func rejectsOversizedPrefixBeforeBodyRead() async {
        var encoded = UInt32(
            AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize + 1,
        ).bigEndian
        let socket = ScriptedAndroidRunnerSocket(
            initialInbound: [Data(bytes: &encoded, count: MemoryLayout<UInt32>.size)],
        )
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: RecordingForwardController(),
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )

        do {
            _ = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
            )
            Issue.record("Expected an over-ceiling prefix to be rejected")
        } catch let error as AndroidRunnerPrivateProtocolError {
            #expect(error == .frameTooLarge)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(await socket.readMaximums == [MemoryLayout<UInt32>.size])
    }

    @Test("Transport teardown is idempotent and removes its forward exactly once")
    func teardownIsIdempotent() async {
        let socket = ScriptedAndroidRunnerSocket()
        let forward = RecordingForwardController()
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: forward,
            forwardLease: Self.lease,
            teardownTimeoutNanoseconds: 1_000_000_000,
        )

        async let first = transport.close()
        async let second = transport.close()
        let reports = await [first, second]

        #expect(reports.map(\.resourceAbsenceProven) == [true, true])
        #expect(await socket.closeCount == 1)
        #expect(await forward.closeCount == 1)
    }

    @Test("A failed TCP connect rolls back the allocated ADB forward")
    func connectFailureRollsBackForward() async {
        let forward = RecordingForwardController()

        do {
            _ = try await AndroidRunnerTransport.open(
                serial: "emulator-5554",
                guestPort: 38181,
                forwardController: forward,
                socketConnector: FailingSocketConnector(),
                timeoutNanoseconds: 1_000_000_000,
            )
            Issue.record("Expected connection setup to fail")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .runnerUnavailable)
            #expect(failure.resourceAbsenceProven)
        } catch {
            Issue.record("Unexpected setup error: \(error)")
        }

        #expect(await forward.openCount == 1)
        #expect(await forward.closeCount == 1)
    }

    private static let lease = AndroidRunnerForwardLease(
        serial: "emulator-5554",
        localPort: 43127,
        guestPort: 38181,
    )
}

actor RecordingAndroidCommandExecutor: AndroidCommandExecuting {
    private var results: [AndroidCommandResult]
    private(set) var commands: [AndroidCommand] = []

    init(results: [AndroidCommandResult]) {
        self.results = results
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        commands.append(command)
        guard !results.isEmpty else {
            throw TrailError(code: .internal, message: "No fake command result remains.")
        }
        return results.removeFirst()
    }
}

actor RecordingForwardController: AndroidRunnerForwardControlling {
    private(set) var openCount = 0
    private(set) var closeCount = 0
    var teardownReport = SessionTeardownReport(resourceAbsenceProven: true)

    func open(
        serial: String,
        guestPort: Int,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidRunnerForwardLease {
        openCount += 1
        return AndroidRunnerForwardLease(
            serial: serial,
            localPort: 43127,
            guestPort: guestPort,
        )
    }

    func close(
        _: AndroidRunnerForwardLease,
        timeoutNanoseconds _: UInt64,
    ) async -> SessionTeardownReport {
        closeCount += 1
        return teardownReport
    }
}

struct FailingSocketConnector: AndroidRunnerSocketConnecting {
    func connect(host _: String, port _: Int) async throws -> any AndroidRunnerSocket {
        throw AndroidRunnerTransportError.connectionFailed
    }
}

actor ScriptedAndroidRunnerSocket: AndroidRunnerSocket {
    typealias WriteObserver = @Sendable (Data) async throws -> [Data]

    private var inbound = Data()
    private var waiter: (
        maximumBytes: Int,
        continuation: CheckedContinuation<Data, any Error>
    )?
    private var cancelledBeforeInstall = false
    private let writeObserver: WriteObserver?
    private(set) var writes: [Data] = []
    private(set) var readMaximums: [Int] = []
    private(set) var closeCount = 0
    private var isClosed = false

    init(
        initialInbound: [Data] = [],
        writeObserver: WriteObserver? = nil,
    ) {
        for chunk in initialInbound {
            inbound.append(chunk)
        }
        self.writeObserver = writeObserver
    }

    func read(maximumBytes: Int) async throws -> Data {
        readMaximums.append(maximumBytes)
        if !inbound.isEmpty {
            return take(maximumBytes: maximumBytes)
        }
        if isClosed { return Data() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelledBeforeInstall || Task.isCancelled {
                    cancelledBeforeInstall = false
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiter = (maximumBytes, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelRead() }
        }
    }

    func write(_ data: Data) async throws {
        guard !isClosed else { throw AndroidRunnerTransportError.connectionClosed }
        writes.append(data)
        if let writeObserver {
            for response in try await writeObserver(data) {
                enqueue(response)
            }
        }
    }

    func close() async throws {
        guard !isClosed else { return }
        closeCount += 1
        isClosed = true
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: Data())
        }
    }

    func enqueue(_ data: Data) {
        guard !isClosed else { return }
        inbound.append(data)
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: take(maximumBytes: waiter.maximumBytes))
        }
    }

    private func take(maximumBytes: Int) -> Data {
        let count = min(maximumBytes, inbound.count)
        let result = Data(inbound.prefix(count))
        inbound.removeFirst(count)
        return result
    }

    private func cancelRead() {
        guard let waiter else {
            cancelledBeforeInstall = true
            return
        }
        self.waiter = nil
        waiter.continuation.resume(throwing: CancellationError())
    }
}
